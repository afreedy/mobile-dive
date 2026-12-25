import CryptoKit
import Foundation
import Network
import os

/// The owner's Mac, running Tools in Bridge/. Every line both ways is sealed
/// with a key only the two of them have, so the network between sees nothing and
/// can't ask for anything.
struct MacPair: Codable, Equatable, Sendable {
    var host: String
    var port: UInt16
    var key: Data
    /// Where the Mac answers from any network, over TLS: `name` or `name:port`.
    var away: String?
    /// `mobiledive://mac?h=192.168.1.5&p=8765&k=…&a=…`, as the bridge prints it.
    init(_ link: String) throws {
        guard let url = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "mobiledive", url.host == "mac" else { throw GlideError.account("That isn’t a link from your Mac.") }
        func field(_ name: String) -> String? { url.queryItems?.first { $0.name == name }?.value }
        guard let host = field("h"), !host.isEmpty, let port = field("p").flatMap(UInt16.init), port > 0, let key = field("k").flatMap(Data.init(base64URL:)), key.count == 32 else { throw GlideError.account("That link is incomplete. Copy it again.") }
        (self.host, self.port, self.key) = (host, port, key)
        if let away = field("a") {
            guard Self.place(away) != nil else { throw GlideError.account("That link is incomplete. Copy it again.") }
            self.away = away
        }
    }
    /// The name the Mac announces itself by on the network. Only the two with the
    /// key can work it out, and it says nothing about the key.
    var tag: String { HMAC<SHA256>.authenticationCode(for: Data("find".utf8), using: SymmetricKey(data: key)).prefix(8).map { String(format: "%02x", $0) }.joined() }
    static func place(_ away: String) -> (host: String, port: UInt16)? {
        let parts = away.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), (1...253).contains(parts[0].count), parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        guard let port = parts.count == 1 ? 443 : UInt16(parts[1]), port > 0 else { return nil }
        return (String(parts[0]), port)
    }
    /// The Mac names its internet address in its sealed hello, so a phone paired
    /// before it had one learns it without a new link.
    static func learn(_ hello: Data, for pair: Self) {
        guard let away = (try? JSONSerialization.jsonObject(with: hello) as? [String: Any])?["away"] as? String, away != pair.away, place(away) != nil,
              var now = saved, now.key == pair.key, now.away != away else { return }
        now.away = away
        if let data = try? JSONEncoder().encode(now) { try? ProviderVault.write(data, ProviderKind.mac.rawValue) }
    }
    static var saved: Self? { ProviderVault.data(ProviderKind.mac.rawValue).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } }
}

/// ChaCha20-Poly1305. What a line belongs to is part of the seal, so an answer
/// can't be moved, repeated or left out unnoticed.
enum MacSeal {
    static func close(_ data: Data, key: Data, about: String) throws -> String {
        try ChaChaPoly.seal(data, using: SymmetricKey(data: key), authenticating: Data(about.utf8)).combined.base64EncodedString()
    }
    static func open(_ line: String, key: Data, about: String) throws -> Data {
        guard let raw = Data(base64Encoded: line) else { throw ProviderFault(kind: .service, code: "mac-line") }
        do { return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: raw), using: SymmetricKey(data: key), authenticating: Data(about.utf8)) } catch { throw ProviderFault(kind: .key, code: "mac-key") }
    }
    /// The question, with the time and a number used once.
    static func question(_ kind: String, _ turn: ModelTurn?, model: String, effort: String?, accounts: [String: String] = [:], key: Data, id: String = UUID().uuidString, at date: Date = Date(), keep: Bool = false, rules: String? = nil) throws -> (line: String, id: String) {
        var body: [String: Any] = ["kind": kind, "id": id, "at": Int(date.timeIntervalSince1970), "model": model]
        body["effort"] = effort
        if !accounts.isEmpty { body["accounts"] = accounts }
        if keep { body["keep"] = true }
        if let rules { body["rules"] = rules }
        if let turn {
            body["rules"] = turn.rules
            if let session = turn.session, !session.isEmpty { body["session"] = session }
            body["messages"] = turn.messages.map { message -> [String: Any] in
                var fields: [String: Any] = ["owner": message.owner, "text": message.text]
                fields["image"] = message.image?.base64EncodedString()
                return fields
            }
        }
        return (try close(try JSONSerialization.data(withJSONObject: body), key: key, about: "ask") + "\n", id)
    }
    enum Answer: Equatable { case text(String), models([ModelChoice]), accounts([MacAccount]), done }
    static func answer(_ line: String, key: Data, id: String, index: Int) throws -> Answer? {
        let data = try open(line, key: key, about: "\(id):\(index)")
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let text = body["text"] as? String { return .text(text) }
        if let choices = body["choices"] as? [[String: Any]] {
            return .models(choices.compactMap { choice in
                guard let id = choice["id"] as? String else { return nil }
                return ModelChoice(id: id, name: choice["name"] as? String ?? id, maker: choice["maker"] as? String ?? "", efforts: choice["efforts"] as? [String] ?? [])
            })
        }
        if let accounts = body["accounts"] as? [[String: Any]] {
            return .accounts(accounts.compactMap { one in
                guard let maker = one["maker"] as? String, let id = one["id"] as? String else { return nil }
                return MacAccount(maker: maker, service: one["service"] as? String ?? maker, account: id, name: one["name"] as? String ?? id, email: one["email"] as? String ?? "", plan: one["plan"] as? String ?? "")
            })
        }
        // A bridge from before it told more than names.
        if let models = body["models"] as? [String] { return .models(models.map { ModelChoice(id: $0, name: $0, efforts: ["low", "medium", "high"]) }) }
        if let code = body["error"] as? String {
            throw ProviderFault(kind: ["allowance": .allowance, "key": .key, "busy": .busy, "model": .model, "account": .key][code] ?? .service, code: "mac-" + String(code.filter(\.isLetter).prefix(20)))
        }
        return body["done"] as? Bool == true ? .done : nil
    }
}

enum MacLink {
    private struct Pooled {
        let pair: MacPair
        let line: MacLine
        let way: Way
        let idleSince: ContinuousClock.Instant
    }
    private static let pool = OSAllocatedUnfairLock(initialState: [Pooled]())
    private static let idleLimit = Duration.seconds(120)

    private static func take(_ pair: MacPair) -> (MacLine, Way)? {
        let now = ContinuousClock.now
        let (found, stale): ((MacLine, Way)?, [MacLine]) = pool.withLock { list in
            var kept = [Pooled]()
            var stale = [MacLine]()
            var chosen: (MacLine, Way)?
            for entry in list.reversed() {
                if !entry.line.isOpen || now - entry.idleSince > idleLimit {
                    stale.append(entry.line)
                    continue
                }
                if chosen == nil, entry.pair == pair {
                    chosen = (entry.line, entry.way)
                } else {
                    kept.append(entry)
                }
            }
            list = kept.reversed()
            return (chosen, stale)
        }
        for line in stale { line.close() }
        return found
    }
    private static func put(_ line: MacLine, way: Way, pair: MacPair) {
        guard line.isOpen else { line.close(); return }
        let evicted: [MacLine] = pool.withLock { list in
            list.append(Pooled(pair: pair, line: line, way: way, idleSince: .now))
            var count = 0
            var kept = [Pooled]()
            var evicted = [MacLine]()
            for entry in list.reversed() {
                if !entry.line.isOpen { evicted.append(entry.line); continue }
                if entry.pair == pair {
                    count += 1
                    if count > 2 { evicted.append(entry.line); continue }
                }
                kept.append(entry)
            }
            list = kept.reversed()
            return evicted
        }
        for old in evicted { old.close() }
    }
    /// Pre-connects to the Mac, verifies its greeting, warms the selected engine, and parks the socket for instant reuse.
    static func warm(_ pair: MacPair, model: String, effort: String?, rules: String) async {
        do {
            let accounts = MacAccounts.saved.chosen
            let pooled = take(pair)
            for attempt in 0..<(pooled == nil ? 1 : 2) {
                let reused = attempt == 0 && pooled != nil
                let (line, way) = reused ? pooled! : try await reach(pair)
                let (question, id) = try MacSeal.question("warm", nil, model: model, effort: effort, accounts: accounts, key: pair.key, keep: true, rules: rules)
                do {
                    try await withTaskCancellationHandler {
                        try await line.send(Data(question.utf8))
                        var index = 0
                        while let next = try await line.next(within: 6) {
                            let answer = try MacSeal.answer(next, key: pair.key, id: id, index: index)
                            index += 1
                            lastWay.withLock { $0 = way }
                            if answer == .done {
                                put(line, way: way, pair: pair)
                                return
                            }
                        }
                        line.close()
                        if reused { throw ProviderFault(kind: .unreachable, code: "mac-cut") }
                    } onCancel: { line.close() }
                    return
                } catch {
                    line.close()
                    if reused, !(error is CancellationError), let fault = error as? ProviderFault, fault.kind == .unreachable { continue }
                    return
                }
            }
        } catch {}
    }
    static func ask(_ pair: MacPair, kind: String, _ turn: ModelTurn?, model: String, effort: String?) -> AsyncThrowingStream<MacSeal.Answer, Error> {
        AsyncThrowingStream { feed in
            let work = Task {
                do {
                    let accounts = MacAccounts.saved.chosen
                    let pooled = take(pair)
                    for attempt in 0..<(pooled == nil ? 1 : 2) {
                        let reused = attempt == 0 && pooled != nil
                        let (line, way) = reused ? pooled! : try await reach(pair)
                        let (question, id) = try MacSeal.question(kind, turn, model: model, effort: effort, accounts: accounts, key: pair.key, keep: true)
                        var index = 0
                        var returned = false
                        defer { if !returned { line.close() } }
                        do {
                            try await withTaskCancellationHandler {
                                try await line.send(Data(question.utf8))
                                while let next = try await line.next(within: index == 0 ? 75 : 40) {
                                    let answer = try MacSeal.answer(next, key: pair.key, id: id, index: index)
                                    index += 1
                                    // Only the right Mac can answer, so look there first next time.
                                    lastWay.withLock { $0 = way }
                                    if let answer { feed.yield(answer) }
                                    if answer == .done {
                                        put(line, way: way, pair: pair)
                                        returned = true
                                        feed.finish()
                                        return
                                    }
                                }
                                // Ended without the last line: something is missing.
                                throw ProviderFault(kind: .unreachable, code: "mac-cut")
                            } onCancel: { line.close() }
                            return
                        } catch {
                            line.close()
                            // A pooled socket may have closed between requests (or belong to an older single-use bridge); retry fresh once.
                            let retryable = reused && index == 0 && !(error is CancellationError) && {
                                guard let fault = error as? ProviderFault else { return true }
                                return fault.kind == .unreachable
                            }()
                            if retryable { continue }
                            throw error
                        }
                    }
                } catch { feed.finish(throwing: error is ProviderFault || error is CancellationError ? error : ProviderFault(kind: .unreachable, code: "mac")) }
            }
            feed.onTermination = { _ in work.cancel() }
        }
    }
    /// The address in the link is only right on the Wi-Fi it was made on. On any
    /// other, the Mac is found by the name it announces. Away from it, by its
    /// address on the internet.
    enum Way: Sendable { case address, name, away }
    /// Which to try, and after how many milliseconds. The internet always gives the
    /// Wi-Fi a head start, so coming home doesn't keep the long way round.
    static func order(last: Way, away: Bool) -> [(way: Way, wait: Int)] {
        let near: [(Way, Int)] = switch last {
        case .address: [(.address, 0), (.name, 300)]
        case .name: [(.name, 0), (.address, 300)]
        case .away: [(.address, 0), (.name, 0)]
        }
        return near + (away ? [(.away, last == .away ? 400 : 1000)] : [])
    }
    private static let lastWay = OSAllocatedUnfairLock(initialState: Way.address)
    /// Tries what worked last, then the others a moment later. The first where the
    /// Mac itself says hello wins: a VPN can open a connection to nobody.
    private static func reach(_ pair: MacPair) async throws -> (MacLine, Way) {
        let ways = order(last: lastWay.withLock { $0 }, away: pair.away != nil)
        var denied = false
        let found = await withTaskGroup(of: Result<(MacLine, Way), Error>?.self) { group in
            for (way, wait) in ways {
                group.addTask {
                    if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
                    guard !Task.isCancelled else { return nil }
                    let line = MacLine(pair, way)
                    do {
                        try await withTaskCancellationHandler { try await line.open(); MacPair.learn(try await line.greeted(pair.key), for: pair) } onCancel: { line.close() }
                        return .success((line, way))
                    } catch { line.close(); return .failure(error) }
                }
            }
            var first: (MacLine, Way)?
            for await next in group {
                switch next {
                case .success(let next): if first == nil { first = next; group.cancelAll() } else { next.0.close() }
                case .failure(let error): if (error as? ProviderFault)?.code == "mac-denied" { denied = true }
                case nil: break
                }
            }
            return first
        }
        try Task.checkCancellation()
        guard let found else { throw ProviderFault(kind: .unreachable, code: denied ? "mac-denied" : "mac") }
        return found
    }
}
/// Lines over one connection.
private final class MacLine: @unchecked Sendable {
    private let link: NWConnection
    /// Seconds to open and to say hello. The internet gets longer than the Wi-Fi.
    private let patience: Double
    private var rest = Data()
    private var offset = 0
    private var scan = 0
    private let openFlag = OSAllocatedUnfairLock(initialState: true)
    var isOpen: Bool { openFlag.withLock { $0 } }
    init(_ pair: MacPair, _ way: MacLink.Way) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        patience = way == .away ? 10 : 4
        tcp.connectionTimeout = Int(patience)
        let place: NWEndpoint = switch way {
        case .address: .hostPort(host: .init(pair.host), port: .init(rawValue: pair.port)!)
        case .name: .service(name: pair.tag, type: "_mobiledive._tcp", domain: "local.", interface: nil)
        case .away: MacPair.place(pair.away ?? "").map { .hostPort(host: .init($0.host), port: .init(rawValue: $0.port)!) } ?? .hostPort(host: .init(pair.host), port: .init(rawValue: pair.port)!)
        }
        // On the internet TLS as well: the relay needs the name, and checks who has it.
        link = NWConnection(to: place, using: NWParameters(tls: way == .away ? .init() : nil, tcp: tcp))
    }
    func open() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (go: CheckedContinuation<Void, Error>) in
            link.stateUpdateHandler = { [weak self, link] state in
                switch state {
                case .ready: once.run { go.resume() }
                case .failed, .cancelled:
                    self?.openFlag.withLock { $0 = false }
                    once.run { go.resume(throwing: ProviderFault(kind: .unreachable, code: "mac")) }
                // iOS keeps a connection waiting, without a word, when the owner has Local Network off.
                case .waiting(let error):
                    let denied = link.currentPath?.unsatisfiedReason == .localNetworkDenied
                    Logger(subsystem: "MobileDive", category: "mac").notice("waiting \(error.debugDescription, privacy: .public) denied \(denied)")
                    if denied {
                        self?.openFlag.withLock { $0 = false }
                        once.run { link.cancel(); go.resume(throwing: ProviderFault(kind: .unreachable, code: "mac-denied")) }
                    }
                default: break
                }
            }
            link.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + patience + 1) { [weak self, link] in
                once.run {
                    self?.openFlag.withLock { $0 = false }
                    link.cancel()
                    go.resume(throwing: ProviderFault(kind: .unreachable, code: "mac"))
                }
            }
        }
    }
    func greeted(_ key: Data) async throws -> Data {
        let late = Task { [weak self, patience] in try await Task.sleep(for: .seconds(patience)); self?.close() }
        defer { late.cancel() }
        guard let line = try await next() else { throw ProviderFault(kind: .unreachable, code: "mac") }
        return try MacSeal.open(line, key: key, about: "here")
    }
    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (go: CheckedContinuation<Void, Error>) in
            link.send(content: data, completion: .contentProcessed { error in if let error { go.resume(throwing: error) } else { go.resume() } })
        }
    }
    /// A Mac that took the question and then went quiet mustn't hold up the call.
    func next(within limit: Double) async throws -> String? {
        let late = OSAllocatedUnfairLock(initialState: false)
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(limit))
            late.withLock { $0 = true }
            self?.close()
        }
        defer { timer.cancel() }
        do {
            let line = try await next()
            if line != nil || !late.withLock({ $0 }) { return line }
        } catch { if !late.withLock({ $0 }) { throw error } }
        throw ProviderFault(kind: .service, code: "mac-slow")
    }
    func next() async throws -> String? {
        while true {
            let base = rest.startIndex
            let start = base + offset
            let from = base + scan
            if from < rest.endIndex, let end = rest[from..<rest.endIndex].firstIndex(of: 10) {
                let line = String(decoding: rest[start..<end], as: UTF8.self)
                offset = end - base + 1
                scan = offset
                if offset == rest.count {
                    rest.removeAll(keepingCapacity: true)
                    offset = 0
                    scan = 0
                } else if offset >= 65_536 && offset * 2 >= rest.count {
                    rest.removeSubrange(base..<(base + offset))
                    scan -= offset
                    offset = 0
                }
                return line
            }
            scan = rest.count
            guard rest.count - offset < 4_000_000 else { throw ProviderFault(kind: .service, code: "mac-line") }
            let (data, ended): (Data?, Bool) = try await withCheckedThrowingContinuation { go in
                link.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, ended, error in
                    if let error { go.resume(throwing: error) } else { go.resume(returning: (data, ended)) }
                }
            }
            if let data { rest.append(data) }
            if ended {
                let tailBase = rest.startIndex
                if !rest[(tailBase + offset)..<rest.endIndex].contains(10) {
                    openFlag.withLock { $0 = false }
                    return nil
                }
            }
        }
    }
    func close() {
        openFlag.withLock { $0 = false }
        link.cancel()
    }
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var ran = false
        func run(_ work: () -> Void) { if lock.withLock({ defer { ran = true }; return !ran }) { work() } }
    }
}
