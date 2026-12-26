import Foundation

/// Asks the services in order. The next one only takes over while nothing has
/// arrived, so half a plan is never followed by another model's start.
@MainActor final class ModelLine {
    let book: ProviderBook
    private let http: URLSession = {
        let setup = URLSessionConfiguration.ephemeral
        setup.timeoutIntervalForRequest = 30
        setup.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: setup)
    }()
    /// Services that turned down how long to think. They are asked without it.
    private var plain = Set<ProviderKind>()
    /// Out of allowance or signed out for this call.
    private var spent = Set<ProviderKind>()
    /// Stable per-call session ID for multi-turn bridge thread reuse and OpenAI prompt caching.
    private let defaultSession = UUID().uuidString
    /// Cached auto-picked models when a service has no explicit model configured.
    private var resolvedModels = [ProviderKind: String]()
    private var warmTask: Task<Void, Never>?
    /// The one that answered last, and fixed notes for the report.
    private(set) var answered: ProviderKind?
    private(set) var notes = [String]()
    init(_ book: ProviderBook) { self.book = book }
    func close() {
        warmTask?.cancel()
        warmTask = nil
        http.invalidateAndCancel()
        MacLink.closeIdle()
    }

    /// Pre-warms the Mac bridge (TCP + engine spare pool) or caches the default model list ahead of the first request.
    func prewarm(rules: String? = nil) {
        warmTask?.cancel()
        warmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let order = self.book.order.filter { !self.spent.contains($0) && ProviderVault.ready($0, self.book) }
            let kind = order.first ?? book.chosen
            var setup = book[kind]
            if plain.contains(kind) { setup.effort = nil }
            if kind == .mac {
                guard let pair = MacPair.saved else { return }
                await MacLink.warm(pair, model: setup.model, effort: setup.effort, rules: rules ?? PlanPrompt.rules())
                return
            }
            if setup.model.isEmpty, resolvedModels[kind] == nil {
                if let list = try? await Self.models(kind, setup, http: http) {
                    let picked = Self.quick(list)
                    if !picked.isEmpty { resolvedModels[kind] = picked }
                }
            } else {
                // Asking for the list also signs in and opens the connection, so the first plan needn't wait for either.
                _ = try? await Self.models(kind, setup, http: http)
            }
        }
    }

    func ask(_ turn: ModelTurn) -> AsyncThrowingStream<String, Error> {
        let turn = turn.session == nil ? ModelTurn(rules: turn.rules, messages: turn.messages, session: defaultSession) : turn
        return AsyncThrowingStream { feed in
            let work = Task { @MainActor in
                var last: Error = ProviderFault(kind: .key, code: "none")
                let order = self.book.order.filter { !self.spent.contains($0) && ProviderVault.ready($0, self.book) }
                for kind in order.isEmpty ? [book.chosen] : order {
                    var began = false, tries = 0
                    while true {
                        do {
                            for try await text in try await stream(kind, turn) { began = true; feed.yield(text) }
                            guard began else { throw ProviderFault(kind: .service, code: "empty") }
                            answered = kind
                            feed.finish()
                            return
                        } catch {
                            if Task.isCancelled || error is CancellationError { feed.finish(throwing: CancellationError()); return }
                            last = error is ProviderFault ? error : ProviderFault(kind: .unreachable, code: "\((error as NSError).code)")
                            let fault = last as! ProviderFault
                            notes.append("\(kind.rawValue) \(fault.code)")
                            if notes.count > 40 { notes.removeFirst(20) }
                            if began { feed.finish(throwing: last); return }
                            tries += 1
                            if fault.kind == .request, book[kind].effort != nil, plain.insert(kind).inserted { continue }
                            if [.key, .allowance].contains(fault.kind) { spent.insert(kind) }
                            // Without another service, a busy one is worth a second try.
                            if tries < 2, [.busy, .unreachable, .service].contains(fault.kind), kind == order.last {
                                try? await Task.sleep(for: .milliseconds(500))
                                continue
                            }
                            break
                        }
                    }
                }
                feed.finish(throwing: last)
            }
            feed.onTermination = { _ in work.cancel() }
        }
    }

    private func stream(_ kind: ProviderKind, _ turn: ModelTurn) async throws -> AsyncThrowingStream<String, Error> {
        var setup = book[kind]
        if plain.contains(kind) { setup.effort = nil }
        if kind == .mac {
            guard let pair = MacPair.saved else { throw ProviderFault(kind: .key, code: "mac-unpaired") }
            let answers = MacLink.ask(pair, kind: "plan", turn, model: setup.model, effort: setup.effort)
            return AsyncThrowingStream { feed in
                let work = Task {
                    do { for try await answer in answers { if case .text(let text) = answer { feed.yield(text) } }; feed.finish() } catch { feed.finish(throwing: error) }
                }
                feed.onTermination = { _ in work.cancel() }
            }
        }
        if setup.model.isEmpty {
            if let cached = resolvedModels[kind], !cached.isEmpty {
                setup.model = cached
            } else {
                setup.model = Self.quick(try await Self.models(kind, setup, http: http))
                guard !setup.model.isEmpty else { throw ProviderFault(kind: .model, code: "no-model") }
                resolvedModels[kind] = setup.model
            }
        }
        var key = try await Self.key(kind)
        var (bytes, response) = try await http.bytes(for: ProviderWire.request(kind, setup, key: key, turn))
        if kind == .chatGPT, (response as? HTTPURLResponse)?.statusCode == 401 {
            key = try await ChatGPTPlanDesk.shared.token(rejected: key)
            (bytes, response) = try await http.bytes(for: ProviderWire.request(kind, setup, key: key, turn))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte); if body.count > 4000 { break } }
            throw ProviderWire.fault(status, body: body)
        }
        let lines = bytes.lines
        return AsyncThrowingStream { feed in
            let work = Task {
                do {
                    for try await line in lines {
                        switch try ProviderWire.read(kind, line) {
                        case .text(let text): feed.yield(text)
                        case .done: feed.finish(); return
                        case nil: continue
                        }
                    }
                    // Gemini just stops. The others say when they are done.
                    feed.finish(throwing: kind == .gemini ? nil : ProviderFault(kind: .unreachable, code: "cut"))
                } catch { feed.finish(throwing: error) }
            }
            feed.onTermination = { _ in work.cancel() }
        }
    }
    private static func key(_ kind: ProviderKind) async throws -> String {
        if kind == .chatGPT { return try await ChatGPTPlanDesk.shared.token() }
        if let key = ProviderVault.key(kind) { return key }
        // A server at home often needs none.
        if kind == .compatible { return "" }
        throw ProviderFault(kind: .key, code: "no-key")
    }
    static func models(_ kind: ProviderKind, _ setup: ProviderSetup, http: URLSession = .shared) async throws -> [(id: String, name: String)] {
        if kind == .mac {
            guard let pair = MacPair.saved else { throw ProviderFault(kind: .key, code: "mac-unpaired") }
            for try await answer in MacLink.ask(pair, kind: "models", nil, model: "", effort: nil) { if case .models(let list) = answer { return list.map { ($0.id, $0.name) } } }
            return []
        }
        let (data, response) = try await http.data(for: ProviderWire.list(kind, setup, key: try await key(kind)))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ProviderWire.fault(status, body: data) }
        return ProviderWire.models(kind, data)
    }
    /// The same with thinking levels, for the page where they are picked.
    static func choices(_ kind: ProviderKind) async throws -> [ModelChoice] {
        if kind == .mac {
            guard let pair = MacPair.saved else { return [] }
            for try await answer in MacLink.ask(pair, kind: "models", nil, model: "", effort: nil) { if case .models(let list) = answer { return list } }
            return []
        }
        return try await models(kind, ProviderBook.saved[kind]).map { ModelChoice(id: $0.id, name: $0.name, efforts: kind == .gemini ? ["minimal", "low", "medium", "high"] : ["none", "low", "medium", "high"]) }
    }
    /// The quick one of a family, if its name says so.
    nonisolated static func quick(_ models: [(id: String, name: String)]) -> String {
        (["terra", "flash", "mini"].lazy.compactMap { word in models.first { $0.id.contains(word) } }.first ?? models.first)?.id ?? ""
    }
}
