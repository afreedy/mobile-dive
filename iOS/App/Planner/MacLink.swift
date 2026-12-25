import CryptoKit
import Foundation
import Network
import os

/// The owner's Mac, running Tools in Bridge/. Every frame both ways is sealed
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

/// ChaCha20-Poly1305. Supports both legacy Base64 JSON lines and zero-copy
/// binary multiplexed framing v2 (zero double-Base64 overhead).
enum MacSeal {
    static let frameMagic: UInt8 = 0x02
    static let frameHeaderLen = 10
    static let frameRequest: UInt8 = 0x01
    static let frameData: UInt8 = 0x02
    static let frameCancel: UInt8 = 0x03

    static func closeRaw(_ data: Data, key: Data, about: String) throws -> Data {
        try ChaChaPoly.seal(data, using: SymmetricKey(data: key), authenticating: Data(about.utf8)).combined
    }
    static func openRaw(_ raw: Data, key: Data, about: String) throws -> Data {
        guard raw.count >= 28 else { throw ProviderFault(kind: .service, code: "mac-line") }
        do { return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: raw), using: SymmetricKey(data: key), authenticating: Data(about.utf8)) } catch { throw ProviderFault(kind: .key, code: "mac-key") }
    }
    static func close(_ data: Data, key: Data, about: String) throws -> String {
        try closeRaw(data, key: key, about: about).base64EncodedString()
    }
    static func open(_ line: String, key: Data, about: String) throws -> Data {
        guard let raw = Data(base64Encoded: line) else { throw ProviderFault(kind: .service, code: "mac-line") }
        return try openRaw(raw, key: key, about: about)
    }

    static func encodeFrame(type: UInt8, streamId: UInt32, payload: Data) -> Data {
        var frame = Data(capacity: frameHeaderLen + payload.count)
        frame.append(frameMagic)
        frame.append(type)
        var sid = streamId.bigEndian
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &sid) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    /// Zero-copy binary v2 REQUEST frame:
    /// `[10B header][ChaCha20-Poly1305([4B jsonLen][UTF-8 JSON][raw JPEG bytes...])]`.
    /// Eliminates both JSON image Base64 and outer ciphertext Base64 (~44% smaller wire payload).
    static func binaryQuestion(
        _ kind: String, _ turn: ModelTurn?, model: String, effort: String?,
        accounts: [String: String] = [:], key: Data, streamId: UInt32,
        id: String = UUID().uuidString, at date: Date = Date(), rules: String? = nil
    ) throws -> (frame: Data, id: String) {
        var body: [String: Any] = ["kind": kind, "id": id, "at": Int(date.timeIntervalSince1970), "model": model, "keep": true]
        body["effort"] = effort
        if !accounts.isEmpty { body["accounts"] = accounts }
        if let rules { body["rules"] = rules }
        var attachments = [Data]()
        if let turn {
            body["rules"] = turn.rules
            if let session = turn.session, !session.isEmpty { body["session"] = session }
            body["messages"] = turn.messages.map { message -> [String: Any] in
                var fields: [String: Any] = ["owner": message.owner, "text": message.text]
                if let image = message.image, !image.isEmpty {
                    fields["imageBytes"] = image.count
                    attachments.append(image)
                }
                return fields
            }
        }
        let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let totalAttach = attachments.reduce(0) { $0 + $1.count }
        var plain = Data(capacity: 4 + jsonData.count + totalAttach)
        var jsonLen = UInt32(jsonData.count).bigEndian
        withUnsafeBytes(of: &jsonLen) { plain.append(contentsOf: $0) }
        plain.append(jsonData)
        for raw in attachments { plain.append(raw) }
        let sealed = try closeRaw(plain, key: key, about: "v2:ask:\(streamId)")
        return (encodeFrame(type: frameRequest, streamId: streamId, payload: sealed), id)
    }

    /// Authenticated in-band CANCEL frame for a single multiplexed stream without closing the socket.
    static func binaryCancel(streamId: UInt32, id: String, key: Data) throws -> Data {
        let plain = try JSONSerialization.data(withJSONObject: ["id": id])
        let sealed = try closeRaw(plain, key: key, about: "v2:cancel:\(streamId)")
        return encodeFrame(type: frameCancel, streamId: streamId, payload: sealed)
    }

    /// Legacy Base64 JSON-line question (kept for cross-check tests and legacy bridges).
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

    static func parseAnswer(_ data: Data) throws -> Answer? {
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

    static func answer(_ line: String, key: Data, id: String, index: Int) throws -> Answer? {
        try parseAnswer(try open(line, key: key, about: "\(id):\(index)"))
    }

    static func binaryAnswer(_ payload: Data, key: Data, streamId: UInt32, seq: UInt32) throws -> Answer? {
        try parseAnswer(try openRaw(payload, key: key, about: "v2:ans:\(streamId):\(seq)"))
    }
}

/// Passive, event-driven network interface tracker for cellular-aware Happy Eyeballs.
/// Sends zero packets and uses zero keepalives.
private final class MacNetwork: @unchecked Sendable {
    static let shared = MacNetwork()
    private let queue = DispatchQueue(label: "dive.mac.net", qos: .utility)
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let cellMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private let anyMonitor = NWPathMonitor()
    private let state = OSAllocatedUnfairLock(initialState: (wifi: false, cell: false, any: false, known: false))

    private init() {
        wifiMonitor.pathUpdateHandler = { [weak self] path in
            self?.state.withLock { $0.wifi = path.status == .satisfied; $0.known = true }
        }
        cellMonitor.pathUpdateHandler = { [weak self] path in
            self?.state.withLock { $0.cell = path.status == .satisfied; $0.known = true }
        }
        anyMonitor.pathUpdateHandler = { [weak self] path in
            self?.state.withLock { $0.any = path.status == .satisfied; $0.known = true }
        }
        wifiMonitor.start(queue: queue)
        cellMonitor.start(queue: queue)
        anyMonitor.start(queue: queue)
    }

    var current: MacLink.NetworkKind {
        state.withLock { s in
            guard s.known else { return .unknown }
            if s.wifi { return .wifi }
            if s.cell { return .cellular }
            return s.any ? .other : .unknown
        }
    }
}

enum MacLink {
    enum NetworkKind: Equatable, Sendable { case wifi, cellular, other, unknown }

    /// The address in the link is only right on the Wi-Fi it was made on. On any
    /// other, the Mac is found by the name it announces. Away from it, by its
    /// address on the internet.
    enum Way: Sendable { case address, name, away }

    /// Cellular-aware Happy Eyeballs:
    /// - On 5G/cellular: 0 ms Funnel start (no wasted LAN/mDNS probes).
    /// - On Wi-Fi: local address/Bonjour start at 0–100 ms, Funnel fallback at 150–200 ms.
    static func order(last: Way, away: Bool, network: NetworkKind = .wifi) -> [(way: Way, wait: Int)] {
        if network == .cellular && away {
            return [(.away, 0)]
        }
        let near: [(Way, Int)] = switch last {
        case .address: [(.address, 0), (.name, 100)]
        case .name: [(.name, 0), (.address, 100)]
        case .away: [(.address, 0), (.name, 0)]
        }
        return near + (away ? [(.away, last == .away ? 150 : 200)] : [])
    }

    private static let lastWay = OSAllocatedUnfairLock(initialState: Way.address)
    private static let muxPool = OSAllocatedUnfairLock(initialState: [MacMux]())
    private static let dialing = OSAllocatedUnfairLock(initialState: [String: Task<MacMux, Error>]())

    /// Closes any idle pooled multiplexed connections (e.g. when a call ends) so no
    /// stale socket wakes the cellular radio later.
    static func closeIdle() {
        let toClose: [MacMux] = muxPool.withLock { list in
            var kept = [MacMux]()
            var idle = [MacMux]()
            for mux in list {
                if mux.activeStreamCount == 0 || !mux.isOpen { idle.append(mux) } else { kept.append(mux) }
            }
            list = kept
            return idle
        }
        for mux in toClose { mux.close() }
    }

    private static func existingMux(for pair: MacPair) -> MacMux? {
        let (found, stale): (MacMux?, [MacMux]) = muxPool.withLock { list in
            var kept = [MacMux]()
            var stale = [MacMux]()
            var chosen: MacMux?
            for mux in list {
                if !mux.isOpen {
                    stale.append(mux)
                    continue
                }
                kept.append(mux)
                if chosen == nil && mux.pair == pair {
                    chosen = mux
                }
            }
            list = kept
            return (chosen, stale)
        }
        for dead in stale { dead.close() }
        return found
    }

    private static func registerMux(_ mux: MacMux) {
        let evicted: [MacMux] = muxPool.withLock { list in
            var kept = [MacMux]()
            var evicted = [MacMux]()
            for old in list {
                if !old.isOpen { evicted.append(old) }
                else if old.pair == mux.pair && old !== mux && old.activeStreamCount == 0 { evicted.append(old) }
                else { kept.append(old) }
            }
            kept.append(mux)
            list = kept
            return evicted
        }
        for old in evicted { old.close() }
    }

    /// Single-flight connection acquisition: concurrent callers (`warm`, `accounts`,
    /// `models`, `plan`) share one Happy Eyeballs dial and one multiplexed `MacMux`.
    private static func acquire(_ pair: MacPair) async throws -> (mux: MacMux, reused: Bool) {
        if let existing = existingMux(for: pair) {
            return (existing, true)
        }
        let key = pair.tag
        let (task, joined): (Task<MacMux, Error>, Bool) = dialing.withLock { map in
            if let inflight = map[key] { return (inflight, true) }
            let created = Task<MacMux, Error> {
                defer { dialing.withLock { _ = $0.removeValue(forKey: key) } }
                let (line, way) = try await reach(pair)
                let network = MacNetwork.shared.current
                let mux = MacMux(pair: pair, line: line, way: way, isCellular: network == .cellular || way == .away)
                registerMux(mux)
                return mux
            }
            map[key] = created
            return (created, false)
        }
        let mux = try await task.value
        return (mux, joined)
    }

    /// Pre-connects to the Mac, verifies its greeting, warms the selected engine over
    /// the multiplexed binary channel, and keeps the socket ready for instant reuse.
    static func warm(_ pair: MacPair, model: String, effort: String?, rules: String) async {
        do {
            let accounts = MacAccounts.saved.chosen
            for attempt in 0..<2 {
                let (mux, reused) = try await acquire(pair)
                do {
                    let stream = mux.openStream(kind: "warm", turn: nil, model: model, effort: effort, accounts: accounts, rules: rules, firstTimeout: 6, nextTimeout: 6)
                    for try await answer in stream {
                        lastWay.withLock { $0 = mux.way }
                        if answer == .done { return }
                    }
                    return
                } catch {
                    if attempt == 0 && reused && !(error is CancellationError) {
                        mux.close()
                        continue
                    }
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
                    for attempt in 0..<2 {
                        let (mux, reused) = try await acquire(pair)
                        var received = 0
                        do {
                            let stream = mux.openStream(kind: kind, turn: turn, model: model, effort: effort, accounts: accounts, rules: nil, firstTimeout: 75, nextTimeout: 40)
                            for try await answer in stream {
                                received += 1
                                lastWay.withLock { $0 = mux.way }
                                feed.yield(answer)
                                if answer == .done {
                                    feed.finish()
                                    return
                                }
                            }
                            throw ProviderFault(kind: .unreachable, code: "mac-cut")
                        } catch {
                            let retryable = attempt == 0 && reused && received == 0 && !(error is CancellationError) && {
                                guard let fault = error as? ProviderFault else { return true }
                                return fault.kind == .unreachable
                            }()
                            if retryable {
                                mux.close()
                                continue
                            }
                            throw error
                        }
                    }
                } catch {
                    feed.finish(throwing: error is ProviderFault || error is CancellationError ? error : ProviderFault(kind: .unreachable, code: "mac"))
                }
            }
            feed.onTermination = { _ in work.cancel() }
        }
    }

    /// Tries cellular-aware Happy Eyeballs routes in parallel. The first where the
    /// Mac itself says hello wins: a VPN can open a connection to nobody.
    private static func reach(_ pair: MacPair) async throws -> (MacLine, Way) {
        let network = MacNetwork.shared.current
        let ways = order(last: lastWay.withLock { $0 }, away: pair.away != nil, network: network)
        var denied = false
        let found = await withTaskGroup(of: Result<(MacLine, Way), Error>?.self) { group in
            for (way, wait) in ways {
                group.addTask {
                    if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
                    guard !Task.isCancelled else { return nil }
                    let line = MacLine(pair, way)
                    do {
                        try await withTaskCancellationHandler {
                            try await line.open()
                            MacPair.learn(try await line.greeted(pair.key), for: pair)
                        } onCancel: { line.close() }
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

/// Multiplexed v2 binary-framed connection over a single NWConnection.
/// Supports concurrent streams and in-band CANCEL frames without tearing down
/// the socket, while avoiding idle cellular keepalives that trigger radio tail energy.
private final class MacMux: @unchecked Sendable {
    let pair: MacPair
    let way: MacLink.Way
    private let line: MacLine
    private let isCellular: Bool

    private final class StreamSlot {
        let id: String
        let streamId: UInt32
        let feed: AsyncThrowingStream<MacSeal.Answer, Error>.Continuation
        var seq: UInt32 = 0
        var timeoutTask: Task<Void, Never>?
        let nextTimeout: Double
        init(id: String, streamId: UInt32, feed: AsyncThrowingStream<MacSeal.Answer, Error>.Continuation, nextTimeout: Double) {
            self.id = id; self.streamId = streamId; self.feed = feed; self.nextTimeout = nextTimeout
        }
    }

    private struct State {
        var nextStreamId: UInt32 = 1
        var streams = [UInt32: StreamSlot]()
        var closed = false
        var idleTimer: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var readerTask: Task<Void, Never>?

    var isOpen: Bool { line.isOpen && !state.withLock { $0.closed } }
    var activeStreamCount: Int { state.withLock { $0.streams.count } }

    init(pair: MacPair, line: MacLine, way: MacLink.Way, isCellular: Bool) {
        self.pair = pair
        self.line = line
        self.way = way
        self.isCellular = isCellular
        self.readerTask = Task { [weak self] in await self?.readLoop() }
    }

    func openStream(
        kind: String, turn: ModelTurn?, model: String, effort: String?,
        accounts: [String: String], rules: String?,
        firstTimeout: Double, nextTimeout: Double
    ) -> AsyncThrowingStream<MacSeal.Answer, Error> {
        AsyncThrowingStream { feed in
            let reg: (streamId: UInt32, reqId: String, frame: Data)? = {
                let (sid, open) = state.withLock { s -> (UInt32, Bool) in
                    guard !s.closed && line.isOpen else { return (0, false) }
                    s.idleTimer?.cancel()
                    s.idleTimer = nil
                    let sid = s.nextStreamId
                    s.nextStreamId &+= 1
                    if s.nextStreamId == 0 { s.nextStreamId = 1 }
                    return (sid, true)
                }
                guard open else { return nil }
                do {
                    let built = try MacSeal.binaryQuestion(kind, turn, model: model, effort: effort, accounts: accounts, key: pair.key, streamId: sid, rules: rules)
                    let slot = StreamSlot(id: built.id, streamId: sid, feed: feed, nextTimeout: nextTimeout)
                    let inserted: Bool = state.withLock { s in
                        guard !s.closed && line.isOpen else { return false }
                        s.streams[sid] = slot
                        return true
                    }
                    guard inserted else { return nil }
                    armTimeout(for: slot, seconds: firstTimeout)
                    return (sid, built.id, built.frame)
                } catch {
                    feed.finish(throwing: error)
                    return nil
                }
            }()
            guard let reg else {
                feed.finish(throwing: ProviderFault(kind: .unreachable, code: "mac-cut"))
                return
            }

            let sendTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.line.send(reg.frame)
                } catch {
                    self.failStream(reg.streamId, error: ProviderFault(kind: .unreachable, code: "mac"))
                }
            }

            feed.onTermination = { [weak self] _ in
                sendTask.cancel()
                self?.cancelStream(reg.streamId, reqId: reg.reqId)
            }
        }
    }

    private func armTimeout(for slot: StreamSlot, seconds: Double) {
        slot.timeoutTask?.cancel()
        let sid = slot.streamId
        slot.timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.failStream(sid, error: ProviderFault(kind: .service, code: "mac-slow"), sendCancel: true)
        }
    }

    /// In-band cancel: aborts only `streamId` on the Mac while keeping the socket alive!
    private func cancelStream(_ streamId: UInt32, reqId: String) {
        let removed: StreamSlot? = state.withLock { s in
            let slot = s.streams.removeValue(forKey: streamId)
            if s.streams.isEmpty && !s.closed { scheduleIdleCloseLocked(&s) }
            return slot
        }
        guard let removed else { return }
        removed.timeoutTask?.cancel()
        guard isOpen, let frame = try? MacSeal.binaryCancel(streamId: streamId, id: reqId, key: pair.key) else { return }
        Task { [weak self] in try? await self?.line.send(frame) }
    }

    private func failStream(_ streamId: UInt32, error: Error, sendCancel: Bool = false) {
        let removed: StreamSlot? = state.withLock { s in
            let slot = s.streams.removeValue(forKey: streamId)
            if s.streams.isEmpty && !s.closed { scheduleIdleCloseLocked(&s) }
            return slot
        }
        guard let removed else { return }
        removed.timeoutTask?.cancel()
        removed.feed.finish(throwing: error)
        if sendCancel, isOpen, let frame = try? MacSeal.binaryCancel(streamId: streamId, id: removed.id, key: pair.key) {
            Task { [weak self] in try? await self?.line.send(frame) }
        }
    }

    private func scheduleIdleCloseLocked(_ s: inout State) {
        s.idleTimer?.cancel()
        // Keep the socket passively open (zero keepalive packets) across natural pauses
        // between voice commands so we neither pay a reconnect on the next turn nor send
        // a premature FIN right after the 5-10s 5G RRC tail drops. Call end closes immediately.
        let delay: Duration = isCellular ? .seconds(45) : .seconds(120)
        s.idleTimer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            let stillIdle = self.state.withLock { $0.streams.isEmpty }
            if stillIdle { self.close() }
        }
    }

    private func readLoop() async {
        do {
            while let (type, streamId, payload) = try await line.nextFrame() {
                guard type == MacSeal.frameData else { continue }
                let slot = state.withLock { $0.streams[streamId] }
                guard let slot else { continue } // Frame for an already-cancelled stream; ignore cleanly!
                let seq = slot.seq
                slot.seq &+= 1
                do {
                    let answer = try MacSeal.binaryAnswer(payload, key: pair.key, streamId: streamId, seq: seq)
                    if let answer {
                        if answer == .done {
                            let doneSlot = state.withLock { s -> StreamSlot? in
                                let removed = s.streams.removeValue(forKey: streamId)
                                if s.streams.isEmpty && !s.closed { scheduleIdleCloseLocked(&s) }
                                return removed
                            }
                            doneSlot?.timeoutTask?.cancel()
                            doneSlot?.feed.yield(.done)
                            doneSlot?.feed.finish()
                        } else {
                            armTimeout(for: slot, seconds: slot.nextTimeout)
                            slot.feed.yield(answer)
                        }
                    }
                } catch {
                    failStream(streamId, error: error)
                }
            }
            failAll(ProviderFault(kind: .unreachable, code: "mac-cut"))
        } catch {
            let fault = error is ProviderFault ? error : ProviderFault(kind: .unreachable, code: "mac-cut")
            failAll(fault)
        }
    }

    private func failAll(_ error: Error) {
        let slots: [StreamSlot] = state.withLock { s in
            s.closed = true
            s.idleTimer?.cancel()
            s.idleTimer = nil
            let all = Array(s.streams.values)
            s.streams.removeAll()
            return all
        }
        line.close()
        for slot in slots {
            slot.timeoutTask?.cancel()
            slot.feed.finish(throwing: error)
        }
    }

    func close() {
        readerTask?.cancel()
        readerTask = nil
        failAll(ProviderFault(kind: .unreachable, code: "mac-cut"))
    }
}

/// Low-level NWConnection wrapper supporting the sealed greeting line followed by
/// zero-copy binary length-prefixed framing. Explicitly disables TCP keepalives
/// to avoid triggering idle cellular radio tail energy.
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
        tcp.enableKeepalive = false // Never send idle keepalives over cellular.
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
        guard let line = try await nextLine() else { throw ProviderFault(kind: .unreachable, code: "mac") }
        return try MacSeal.open(line, key: key, about: "here")
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (go: CheckedContinuation<Void, Error>) in
            link.send(content: data, completion: .contentProcessed { error in if let error { go.resume(throwing: error) } else { go.resume() } })
        }
    }

    private func receiveMore() async throws -> Bool {
        let (data, ended): (Data?, Bool) = try await withCheckedThrowingContinuation { go in
            link.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, ended, error in
                if let error { go.resume(throwing: error) } else { go.resume(returning: (data, ended)) }
            }
        }
        if let data { rest.append(data) }
        if ended { openFlag.withLock { $0 = false } }
        return ended
    }

    private func compactBufferIfNeeded() {
        let base = rest.startIndex
        if offset == rest.count {
            rest.removeAll(keepingCapacity: true)
            offset = 0
            scan = 0
        } else if offset >= 65_536 && offset * 2 >= rest.count {
            rest.removeSubrange(base..<(base + offset))
            scan = max(0, scan - offset)
            offset = 0
        }
    }

    func nextLine() async throws -> String? {
        while true {
            let base = rest.startIndex
            let start = base + offset
            let from = base + scan
            if from < rest.endIndex, let end = rest[from..<rest.endIndex].firstIndex(of: 10) {
                let line = String(decoding: rest[start..<end], as: UTF8.self)
                offset = end - base + 1
                scan = offset
                compactBufferIfNeeded()
                return line
            }
            scan = rest.count
            guard rest.count - offset < 4_000_000 else { throw ProviderFault(kind: .service, code: "mac-line") }
            let ended = try await receiveMore()
            if ended {
                let tailBase = rest.startIndex
                if !rest[(tailBase + offset)..<rest.endIndex].contains(10) {
                    return nil
                }
            }
        }
    }

    /// Reads one zero-copy binary v2 frame: `[magic:1][type:1][streamId:4 BE][payloadLen:4 BE][payload]`.
    func nextFrame() async throws -> (type: UInt8, streamId: UInt32, payload: Data)? {
        while true {
            let available = rest.count - offset
            if available >= MacSeal.frameHeaderLen {
                let base = rest.startIndex + offset
                guard rest[base] == MacSeal.frameMagic else {
                    throw ProviderFault(kind: .service, code: "mac-line")
                }
                let type = rest[base + 1]
                let streamId = (UInt32(rest[base + 2]) << 24) | (UInt32(rest[base + 3]) << 16) | (UInt32(rest[base + 4]) << 8) | UInt32(rest[base + 5])
                let payloadLen = Int((UInt32(rest[base + 6]) << 24) | (UInt32(rest[base + 7]) << 16) | (UInt32(rest[base + 8]) << 8) | UInt32(rest[base + 9]))
                guard payloadLen <= 12_000_000 else { throw ProviderFault(kind: .service, code: "mac-line") }
                let total = MacSeal.frameHeaderLen + payloadLen
                if available >= total {
                    let payloadStart = base + MacSeal.frameHeaderLen
                    let payload = Data(rest[payloadStart..<(payloadStart + payloadLen)])
                    offset += total
                    scan = offset
                    compactBufferIfNeeded()
                    return (type, streamId, payload)
                }
            }
            guard available < 12_000_000 else { throw ProviderFault(kind: .service, code: "mac-line") }
            let ended = try await receiveMore()
            if ended && (rest.count - offset) < MacSeal.frameHeaderLen {
                return nil
            }
        }
    }

    func close() {
        let shouldCancel = openFlag.withLock { wasOpen -> Bool in
            defer { wasOpen = false }
            return wasOpen
        }
        if shouldCancel { link.cancel() }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var ran = false
        func run(_ work: () -> Void) { if lock.withLock({ defer { ran = true }; return !ran }) { work() } }
    }
}
