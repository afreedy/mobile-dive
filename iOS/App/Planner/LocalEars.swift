import AVFoundation
import Foundation
import Speech

/// Decides when to stop and read what was said. It goes by the quiet after the
/// voice, because the text arrives in bursts and late.
struct EarsEnd {
    private var since = 0.0, held = false, grace = 0.6
    /// When the voice first came after that. A long silence before it is no speech.
    private var began: Double?
    /// A new sentence starts to count from here.
    mutating func begin(at now: Double) { since = now; began = nil; held = false; grace = 0.6 }
    /// It was loud, but nothing is written down. On a busy phone the text can
    /// still come, and then it is no leftover.
    mutating func nothing(at now: Double) { since = now; began = nil; held = false; grace = 0 }
    /// What was read isn't a whole request yet, so give its owner more time.
    mutating func hold() { held = true }
    /// `written` is when text last came in. A voice too soft to count as loud
    /// still gets written down. Text right after the start is the last sentence's.
    mutating func ends(quiet: Double, written: Double = 0, now: Double) -> Bool {
        // In a noisy room it is never quiet, but the text still comes to an end.
        if written > since + grace, now - written >= (held ? 1.8 : 1.05) { return true }
        // Nobody spoke. After a pause in a sentence, what was read still counts.
        if quiet <= since, !held { return false }
        if quiet > since, began == nil { began = quiet }
        // Music never gets quiet, so a long stretch is read anyway.
        // Don't finalize right on top of a freshly emitted word while the recognizer is still decoding.
        let settled = written <= since || now - written >= 0.14
        return (now - quiet >= (held ? 1.05 : 0.33) && settled) || now - (began ?? now) >= 20
    }
    /// Early sign of a pause so the planner can prepare before finalization.
    func pausing(quiet: Double, written: Double, now: Double) -> Bool {
        guard !held else { return false }
        if quiet > since, now - quiet >= 0.12, written <= since || now - written >= 0.08 { return true }
        return written > since + grace && now - written >= 0.25
    }
    func spoke(_ loud: Double) -> Bool { loud > since }
    /// "Turn on" and "and then" are not whole requests.
    static func hanging(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init), last = words.last ?? "", before = words.dropLast().last ?? ""
        // "Turn it on" and "which version am I on" are whole, "and tell me" isn't.
        if last == "on" { return !["it", "this", "that", "them", "i", "am", "is"].contains(before) }
        if last == "me" { return ["tell", "show"].contains(before) }
        return ["and", "then", "the", "a", "an", "to", "in", "on", "my", "with", "for", "of", "or", "um", "uh"].contains(last)
    }
}

/// Speech to text on this iPhone. The sound never leaves it, and no service has
/// to support audio.
final class LocalEars: @unchecked Sendable {
    struct Words: Sendable, Equatable {
        let text: String; let final: Bool
        /// Its owner has just stopped talking, and may be done.
        var pause = false
    }

    private enum ModuleKind: Sendable {
        case dictation(Locale)
        case speech(Locale)
        func make() -> any SpeechModule {
            switch self {
            case .dictation(let locale):
                DictationTranscriber(locale: locale, contentHints: [.shortForm, .farField], transcriptionOptions: [], reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
            case .speech(let locale):
                SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            }
        }
    }
    private struct Standby: @unchecked Sendable {
        let localeKey: String
        let module: any SpeechModule
        let analyzer: SpeechAnalyzer
        let format: AVAudioFormat
    }
    private static let cacheLock = NSLock()
    private static var cachedKind = [String: ModuleKind]()
    private static var cachedFormat = [String: AVAudioFormat]()
    private static var standby: Standby?
    private static var warmTasks = [String: Task<Void, Never>]()
    private static let sharedSource = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    private let microphone: LiveVoice
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?, converter: AVAudioConverter?
    private var fastFloat32 = false
    private var scratch: AVAudioPCMBuffer?
    private let source = LocalEars.sharedSource
    private var work = [Task<Void, Never>]()
    // Guarded by `lock`.
    private var fed = 0.0, written = 0.0, settled = "", moving = "", ended = false
    private var settleWaiter: CheckedContinuation<Void, Never>?
    private var feed: AsyncThrowingStream<Words, Error>.Continuation?

    init(_ microphone: LiveVoice) { self.microphone = microphone }

    /// Downloads Apple's speech files for this language the first time. The
    /// dictation one knows names it is told about, and keeps first words that
    /// the quicker one drops.
    static func prepare(_ locale: Locale = .current) async throws -> any SpeechModule {
        let key = locale.identifier
        if let kind = cacheLock.withLock({ cachedKind[key] }) { return kind.make() }
        if let known = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            let kind = ModuleKind.dictation(known)
            let module = kind.make()
            if (try? await install([module])) != nil {
                cacheLock.withLock { cachedKind[key] = kind }
                return module
            }
        }
        guard SpeechTranscriber.isAvailable, let known = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw FlightFault.service("Speech on this iPhone doesn’t support your language yet.", by: "Apple")
        }
        let kind = ModuleKind.speech(known)
        let module = kind.make()
        try await install([module])
        cacheLock.withLock { cachedKind[key] = kind }
        return module
    }
    /// Resolves speech assets and loads the on-device model into process memory ahead of
    /// time so `open()` can begin listening almost immediately.
    static func prewarm(_ locale: Locale = .current) async {
        let key = locale.identifier
        let task: Task<Void, Never> = cacheLock.withLock {
            if let existing = warmTasks[key] { return existing }
            if standby?.localeKey == key { return Task {} }
            let created = Task {
                defer { cacheLock.withLock { _ = warmTasks.removeValue(forKey: key) } }
                guard let module = try? await prepare(locale) else { return }
                let format: AVAudioFormat?
                if let cached = cacheLock.withLock({ cachedFormat[key] }) {
                    format = cached
                } else {
                    format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: sharedSource)
                    if let format { cacheLock.withLock { cachedFormat[key] = format } }
                }
                guard let format else { return }
                let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
                guard (try? await analyzer.prepareToAnalyze(in: format)) != nil else { return }
                let old: Standby? = cacheLock.withLock {
                    let prev = standby
                    standby = Standby(localeKey: key, module: module, analyzer: analyzer, format: format)
                    return prev
                }
                if let old { await old.analyzer.cancelAndFinishNow() }
            }
            warmTasks[key] = created
            return created
        }
        await task.value
    }
    /// Names it should expect, such as the apps on this iPhone. They stay here.
    func expect(_ names: [String]) {
        let context = AnalysisContext()
        context.contextualStrings[.general] = names
        let analyzer = analyzer
        Task { try? await analyzer?.setContext(context) }
    }
    private static func install(_ modules: [any SpeechModule]) async throws {
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) { try await request.downloadAndInstall() }
    }

    func open() async throws -> AsyncThrowingStream<Words, Error> {
        let locale = Locale.current
        let key = locale.identifier
        if let inflight = Self.cacheLock.withLock({ Self.warmTasks[key] }) { await inflight.value }

        let module: any SpeechModule
        let format: AVAudioFormat
        let analyzer: SpeechAnalyzer
        if let ready: Standby = Self.cacheLock.withLock({
            guard Self.standby?.localeKey == key else { return nil }
            defer { Self.standby = nil }
            return Self.standby
        }) {
            module = ready.module
            format = ready.format
            analyzer = ready.analyzer
        } else {
            module = try await Self.prepare(locale)
            if let cached = Self.cacheLock.withLock({ Self.cachedFormat[key] }) {
                format = cached
            } else {
                guard let resolved = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: source) else {
                    throw FlightFault.service("Speech on this iPhone couldn’t start.", by: "Apple")
                }
                Self.cacheLock.withLock { Self.cachedFormat[key] = resolved }
                format = resolved
            }
            analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
            try await analyzer.prepareToAnalyze(in: format)
        }

        let (sound, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(500))
        let (words, feed) = AsyncThrowingStream<Words, Error>.makeStream()
        self.analyzer = analyzer
        self.input = input
        self.format = format
        self.feed = feed
        if format == source {
            converter = nil
            fastFloat32 = false
        } else if format.sampleRate == 16_000, format.channelCount == 1, format.commonFormat == .pcmFormatFloat32 {
            converter = nil
            fastFloat32 = true
        } else {
            converter = AVAudioConverter(from: source, to: format)
            converter?.primeMethod = .none
            fastFloat32 = false
        }
        if let module = module as? SpeechTranscriber { follow(module.results) { ($0.text, $0.range, $0.isFinal) } }
        if let module = module as? DictationTranscriber { follow(module.results) { ($0.text, $0.range, $0.isFinal) } }
        try await analyzer.start(inputSequence: sound)
        microphone.send = { [weak self] in self?.hear($0) }
        work.append(Task { [weak self] in
            var end = EarsEnd()
            end.begin(at: ProcessInfo.processInfo.systemUptime)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(15))
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime, held = held
                let loud = microphone.lastLoud
                let written = lock.withLock { self.written }
                guard end.ends(quiet: loud, written: written, now: now) else {
                    if !held, end.pausing(quiet: loud, written: written, now: now) {
                        let text = lock.withLock { (self.settled + self.moving).trimmingCharacters(in: .whitespacesAndNewlines) }
                        if text != hinted, !text.isEmpty, !EarsEnd.hanging(text) { hinted = text; feed.yield(Words(text: text, final: false, pause: true)) }
                    }
                    continue
                }
                let text = await read()
                if text.isEmpty { end.nothing(at: now) } else if EarsEnd.hanging(text), !held { self.held = true; end.hold() } else { hand(over: text); end.begin(at: now) }
            }
        })
        return words
    }
    /// Only touched by the task above.
    private var held = false, hinted = ""

    private func follow<S: AsyncSequence & Sendable>(_ results: S, _ read: @escaping @Sendable (S.Element) -> (AttributedString, CMTimeRange, Bool)) {
        work.append(Task { [weak self] in
            do {
                for try await result in results {
                    let (text, range, final) = read(result)
                    self?.take(String(text.characters), from: range.start.seconds, final: final)
                }
            } catch { if !Task.isCancelled { self?.feed?.finish(throwing: error) } }
        })
    }
    private func take(_ text: String, from start: Double, final: Bool) {
        let (whole, waiter): (String?, CheckedContinuation<Void, Never>?) = lock.withLock {
            guard !ended else { return (nil, nil) }
            // The full stop of the last sentence can turn up in front of this one.
            let text = settled.isEmpty ? String(text.drop { !$0.isLetter && !$0.isNumber }) : text
            let now = ProcessInfo.processInfo.systemUptime
            if !text.isEmpty { written = now }
            if final {
                settled += text
                moving = ""
            } else {
                moving = text
            }
            let waiter: CheckedContinuation<Void, Never>? = final ? settleWaiter : nil
            if final { settleWaiter = nil }
            return ((settled + moving).trimmingCharacters(in: .whitespacesAndNewlines), waiter)
        }
        waiter?.resume()
        if let whole, !whole.isEmpty { feed?.yield(Words(text: whole, final: false)) }
    }
    /// Has everything heard until now written down, and reads it.
    private func read() async -> String {
        let time = lock.withLock { fed }
        try? await analyzer?.finalize(through: CMTime(seconds: time, preferredTimescale: 16_000))
        // If finalization hasn't already delivered the final result, wake as soon as it arrives.
        await waitForSettled()
        return lock.withLock { (settled + moving).trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    private func waitForSettled() async {
        guard !lock.withLock({ moving.isEmpty || ended }) else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if moving.isEmpty || ended { return true }
                settleWaiter = cont
                return false
            }
            if resumeNow { cont.resume(); return }
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(20))
                let pending: CheckedContinuation<Void, Never>? = self?.lock.withLock {
                    defer { self?.settleWaiter = nil }
                    return self?.settleWaiter
                }
                pending?.resume()
            }
        }
    }
    private func hand(over text: String) {
        held = false
        hinted = ""
        lock.withLock { settled = ""; moving = "" }
        feed?.yield(Words(text: text, final: true))
    }
    /// 16 kHz mono from the shared microphone, in pieces of 20 ms.
    private func hear(_ sound: Data) {
        let count = AVAudioFrameCount(sound.count / 2)
        guard count > 0, let format else { return }
        lock.withLock { fed += Double(count) / 16_000 }
        if fastFloat32 {
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
                  let dst = out.floatChannelData?[0] else { return }
            out.frameLength = count
            let n = Int(count)
            sound.withUnsafeBytes { raw in
                guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                let scale: Float = 1.0 / 32_768.0
                for i in 0..<n { dst[i] = Float(Int16(littleEndian: src[i])) * scale }
            }
            pass(out)
            return
        }
        guard let converter else {
            guard let piece = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else { return }
            piece.frameLength = count
            sound.withUnsafeBytes { raw in if let base = raw.baseAddress { memcpy(piece.int16ChannelData![0], base, sound.count) } }
            pass(piece)
            return
        }
        if (scratch?.frameCapacity ?? 0) < count {
            scratch = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count)
        }
        guard let piece = scratch else { return }
        piece.frameLength = count
        sound.withUnsafeBytes { raw in if let base = raw.baseAddress { memcpy(piece.int16ChannelData![0], base, sound.count) } }
        let room = AVAudioFrameCount(Double(count) * format.sampleRate / 16_000) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
        var given = false
        converter.convert(to: out, error: nil) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : piece
        }
        if out.frameLength > 0 { pass(out) }
    }
    /// A full queue drops the oldest sound. The report should say so.
    private func pass(_ sound: AVAudioPCMBuffer) {
        if case .dropped(let old) = input?.yield(AnalyzerInput(buffer: sound)) {
            if #available(iOS 27, macOS 27, *) {
                microphone.lost(UInt((old.bufferDuration.seconds * 16_000).rounded()))
            } else {
                microphone.lost(UInt(old.buffer.frameLength))
            }
        }
    }
    func close() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            ended = true
            defer { settleWaiter = nil }
            return settleWaiter
        }
        waiter?.resume()
        microphone.send = nil
        input?.finish()
        feed?.finish()
        work.forEach { $0.cancel() }
        let analyzer = analyzer
        Task { await analyzer?.cancelAndFinishNow() }
    }
}
