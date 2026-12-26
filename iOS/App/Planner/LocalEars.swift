import AVFoundation
import Foundation
import Speech

/// Semantic endpointing: decides when to finalize speech using both acoustic
/// silence and utterance completeness, replacing fixed timers and 15 ms polling.
struct EarsEnd {
    enum Completeness: Equatable, Sendable {
        /// Short steering or complete single-shot commands ("stop", "open maps", "turn on dark mode").
        case immediateCommand
        /// A short command that is whole, but that often goes on: "open Notes … and find".
        case shortCommand
        /// Syntactically complete sentence or question.
        case complete
        /// Unclassified / empty text (fallback baseline timings).
        case neutral
        /// Semantically hanging or mid-clause ("open settings and", "turn on", "search for").
        case incomplete
    }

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

    /// Classifies partial transcript completeness for semantic endpointing.
    static func classify(_ text: String) -> Completeness {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .neutral }
        if hanging(trimmed) { return .incomplete }
        let words = trimmed.lowercased().filter { $0 != "'" && $0 != "’" }
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return .neutral }

        // Strip common wake/filler prefixes to inspect the core command.
        var core = words
        while let first = core.first, core.count > 1,
              ["kestrel", "hey", "ok", "okay", "please", "now", "just", "um", "uh"].contains(first) {
            core.removeFirst()
        }
        while let last = core.last, core.count > 1,
              ["please", "now", "kestrel", "thanks"].contains(last) {
            core.removeLast()
        }
        let joined = core.joined(separator: " ")

        // Immediate steering / navigation commands finish right away.
        if ["stop", "stop it", "stop that", "cancel", "cancel it", "never mind", "nevermind", "forget it",
            "wait", "wait a second", "wait a sec", "hold on", "hang on", "pause", "pause it",
            "continue", "go on", "carry on", "keep going", "resume", "go ahead", "unpause",
            "go home", "home screen", "go back", "scroll down", "scroll up",
            "swipe up", "swipe down", "swipe left", "swipe right",
            "quick swipe up", "quick swipe down", "quick swipe left", "quick swipe right",
            "app switcher"].contains(joined) {
            return .immediateCommand
        }
        // Complete short verb + object commands ("open maps", "tap general", "turn on dark mode").
        if let first = core.first {
            if ["open", "launch", "tap", "click", "press", "select"].contains(first), (2...3).contains(core.count) {
                return .shortCommand
            }
            if core.count >= 3 && core.count <= 5,
               (joined.hasPrefix("turn on ") || joined.hasPrefix("turn off ") ||
                joined.hasPrefix("switch on ") || joined.hasPrefix("switch off ") ||
                joined.hasPrefix("enable ") || joined.hasPrefix("disable ")) {
                return .shortCommand
            }
        }
        // Terminal punctuation or complete multi-word questions/statements.
        if trimmed.hasSuffix("?") || trimmed.hasSuffix(".") || trimmed.hasSuffix("!") {
            return words.count >= 2 ? .complete : .neutral
        }
        if words.count >= 4 {
            return .complete
        }
        return .neutral
    }

    private func thresholds(for text: String) -> (quietGap: Double, settleGap: Double, writtenGap: Double, pauseQuiet: Double, pauseWritten: Double) {
        if held {
            return (quietGap: 1.05, settleGap: 0.14, writtenGap: 1.8, pauseQuiet: 0.25, pauseWritten: 0.45)
        }
        switch Self.classify(text) {
        case .immediateCommand:
            return (quietGap: 0.16, settleGap: 0.07, writtenGap: 0.55, pauseQuiet: 0.08, pauseWritten: 0.16)
        case .shortCommand:
            return (quietGap: 0.50, settleGap: 0.07, writtenGap: 0.75, pauseQuiet: 0.08, pauseWritten: 0.16)
        case .complete:
            return (quietGap: 0.55, settleGap: 0.10, writtenGap: 0.75, pauseQuiet: 0.10, pauseWritten: 0.20)
        case .neutral:
            return (quietGap: 0.45, settleGap: 0.14, writtenGap: 1.05, pauseQuiet: 0.12, pauseWritten: 0.25)
        case .incomplete:
            return (quietGap: 0.90, settleGap: 0.16, writtenGap: 1.65, pauseQuiet: 0.30, pauseWritten: 0.55)
        }
    }

    /// `written` is when text last came in. A voice too soft to count as loud
    /// still gets written down. Text right after the start is the last sentence's.
    mutating func ends(quiet: Double, written: Double = 0, now: Double, text: String = "") -> Bool {
        let t = thresholds(for: text)
        // In a noisy room it is never quiet, but the text still comes to an end.
        if written > since + grace, now - written >= t.writtenGap { return true }
        // Nobody spoke. After a pause in a sentence, what was read still counts.
        if quiet <= since, !held { return false }
        if quiet > since, began == nil { began = quiet }
        // Music never gets quiet, so a long stretch is read anyway.
        // Don't finalize right on top of a freshly emitted word while the recognizer is still decoding.
        let settled = written <= since || now - written >= t.settleGap
        return (now - quiet >= t.quietGap && settled) || now - (began ?? now) >= 20
    }

    /// Early sign of a pause so the planner can prepare before finalization.
    func pausing(quiet: Double, written: Double, now: Double, text: String = "") -> Bool {
        guard !held else { return false }
        let t = thresholds(for: text)
        if quiet > since, now - quiet >= t.pauseQuiet, written <= since || now - written >= 0.06 { return true }
        return written > since + grace && now - written >= t.pauseWritten
    }

    /// Exact seconds until the next pause hint or finalization deadline, or `nil` when idle
    /// so the endpoint task can sleep with zero polling wakeups during silence.
    func nextWakeDelay(quiet: Double, written: Double, now: Double, text: String = "", hinted: Bool = false) -> Double? {
        let t = thresholds(for: text)
        var earliest: Double?
        func consider(_ target: Double) {
            let rem = max(0.005, target - now)
            earliest = earliest.map { min($0, rem) } ?? rem
        }
        if written > since + grace {
            consider(written + t.writtenGap)
            if !held && !hinted { consider(written + t.pauseWritten) }
        }
        if quiet > since || held {
            let quietTarget = max(quiet + t.quietGap, written > since ? written + t.settleGap : 0)
            consider(quietTarget)
            if let began { consider(began + 20) }
            if !held && !hinted && quiet > since {
                let hintTarget = max(quiet + t.pauseQuiet, written > since ? written + 0.06 : 0)
                consider(hintTarget)
            }
        }
        return earliest
    }

    func spoke(_ loud: Double) -> Bool { loud > since }

    /// "Turn on", "open", "search for", and "and then" are not whole requests.
    static func hanging(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init), last = words.last ?? "", before = words.dropLast().last ?? ""
        // "Turn it on" and "which version am I on" are whole, "and tell me" isn't.
        if last == "on" { return !["it", "this", "that", "them", "i", "am", "is", "hold", "hang", "go", "carry"].contains(before) }
        if last == "off" { return words.count <= 2 && ["turn", "switch"].contains(before) }
        if last == "me" { return ["tell", "show", "remind", "send", "give"].contains(before) }
        // Single dangling transitive verbs awaiting their target object.
        if words.count == 1 && ["open", "tap", "click", "press", "select", "turn", "set", "switch", "search", "find", "text", "call", "send", "add", "remind", "change", "enable", "disable", "go", "show", "tell"].contains(last) {
            return true
        }
        // Multi-word clauses ending in dangling verb/preposition/conjunction.
        if ["open", "tap", "click", "set", "search", "find", "text", "call", "send", "add", "remind", "change", "enable", "disable"].contains(last) {
            return true
        }
        return ["and", "then", "the", "a", "an", "to", "in", "on", "my", "with", "for", "of", "or", "um", "uh", "into", "from", "at", "about"].contains(last)
    }
}

/// Speech to text on this iPhone. The sound never leaves it, and no service has
/// to support audio. Gates `SpeechAnalyzer` behind lightweight VAD + AEC so
/// silence and Kestrel's own TTS stop burning ASR cycles.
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
    private let aec = EchoCanceller()
    private let vad = VoiceActivityGate()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?, converter: AVAudioConverter?
    private var fastFloat32 = false
    private var scratch: AVAudioPCMBuffer?
    private let source = LocalEars.sharedSource
    private var work = [Task<Void, Never>]()
    // Guarded by `lock`.
    private var fed = 0.0, written = 0.0, speechLoud = 0.0, settled = "", moving = "", ended = false, finishing = false
    private var settleWaiter: CheckedContinuation<Void, Never>?
    private var endpointWaiter: CheckedContinuation<Void, Never>?
    private var endpointPending = false
    private var feed: AsyncThrowingStream<Words, Error>.Continuation?

    init(_ microphone: LiveVoice) { self.microphone = microphone }

    var gateStats: VoiceActivityGate.Stats { vad.currentStats }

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
        microphone.sendReference = { [weak self] samples, rate in
            guard let self else { return }
            if samples.isEmpty || rate <= 0 { self.aec.clearReference() }
            else { self.aec.pushReference(samples, sampleRate: rate) }
        }
        microphone.send = { [weak self] in self?.hear($0) }
        // Event-driven semantic endpoint loop: sleeps indefinitely during silence
        // and schedules exact deadline wakes only while an utterance is active.
        work.append(Task { [weak self] in
            var end = EarsEnd()
            end.begin(at: ProcessInfo.processInfo.systemUptime)
            while !Task.isCancelled {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let held = self.held
                let (written, loud, currentText, isEnded): (Double, Double, String, Bool) = self.lock.withLock {
                    let combined = (self.settled + self.moving).trimmingCharacters(in: .whitespacesAndNewlines)
                    return (self.written, self.speechLoud, combined, self.ended)
                }
                if isEnded { return }
                if end.ends(quiet: loud, written: written, now: now, text: currentText) {
                    let text = await self.read()
                    if text.isEmpty {
                        end.nothing(at: now)
                    } else if EarsEnd.hanging(text), !held {
                        self.held = true
                        end.hold()
                    } else {
                        self.hand(over: text)
                        end.begin(at: ProcessInfo.processInfo.systemUptime)
                    }
                    continue
                }
                if !held, !currentText.isEmpty, end.pausing(quiet: loud, written: written, now: now, text: currentText) {
                    if currentText != self.hinted, !EarsEnd.hanging(currentText) {
                        self.hinted = currentText
                        feed.yield(Words(text: currentText, final: false, pause: true))
                    }
                }
                let delay = end.nextWakeDelay(quiet: loud, written: written, now: now, text: currentText, hinted: !self.hinted.isEmpty && self.hinted == currentText)
                await self.waitEndpointEvent(timeout: delay)
            }
        })
        return words
    }
    /// Loud frames in a row. Only touched where the microphone comes in.
    private var voiced = 0
    /// Only touched by the task above.
    private var held = false, hinted = ""

    private func signalEndpoint() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            if let cont = endpointWaiter {
                endpointWaiter = nil
                return cont
            }
            endpointPending = true
            return nil
        }
        waiter?.resume()
    }

    private func waitEndpointEvent(timeout: Double?) async {
        let immediate: Bool = lock.withLock {
            if ended { return true }
            if endpointPending {
                endpointPending = false
                return true
            }
            return false
        }
        if immediate { return }

        var timerTask: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = lock.withLock {
                    if ended || Task.isCancelled { return true }
                    if endpointPending {
                        endpointPending = false
                        return true
                    }
                    endpointWaiter = cont
                    return false
                }
                if resumeNow { cont.resume(); return }
                if let timeout {
                    timerTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(timeout))
                        self?.signalEndpoint()
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.signalEndpoint()
        }
        timerTask?.cancel()
    }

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
        signalEndpoint()
        if let whole, !whole.isEmpty { feed?.yield(Words(text: whole, final: false)) }
    }
    /// Has everything heard until now written down, and reads it.
    private func read() async -> String {
        let time = lock.withLock { finishing = true; return fed }
        if time > 0 {
            try? await analyzer?.finalize(through: CMTime(seconds: time, preferredTimescale: 16_000))
        }
        lock.withLock { finishing = false }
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
    /// Runs AEC (when TTS is active) and lightweight VAD gating before feeding `SpeechAnalyzer`.
    private func hear(_ sound: Data) {
        let sampleCount = sound.count / 2
        guard sampleCount > 0, format != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime

        // 1. Acoustic Echo Cancellation when Kestrel is speaking on speaker.
        var effectivePCM = sound
        var aecResult: EchoCanceller.Result?
        if aec.isReferenceActive {
            var floats = [Float](repeating: 0, count: sampleCount)
            let invScale: Float = 1.0 / 32_768.0
            sound.withUnsafeBytes { raw in
                guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                for i in 0..<sampleCount { floats[i] = Float(Int16(littleEndian: src[i])) * invScale }
            }
            let res = aec.processMic(&floats, at: now)
            aecResult = res
            if res.active {
                var cleaned = Data(count: sampleCount * 2)
                cleaned.withUnsafeMutableBytes { outRaw in
                    guard let dst = outRaw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                    for i in 0..<sampleCount {
                        let v = floats[i] * 32_768.0
                        let clamped = max(-32_768.0, min(32_767.0, v.isNaN ? 0 : v))
                        dst[i] = Int16(clamping: Int32(clamped)).littleEndian
                    }
                }
                effectivePCM = cleaned
            }
        }

        // 2. Lightweight VAD with 300 ms pre-roll ring buffer.
        let hasPendingText = lock.withLock { !settled.isEmpty || !moving.isEmpty }
        let (decision, speechDetected) = vad.process(pcm16: effectivePCM, aec: aecResult, forceOpen: false)
        // A noisy room is loud for a frame now and then. Only a voice stays loud, and
        // counting those frames kept a finished request waiting for over a second.
        voiced = speechDetected ? voiced + 1 : 0
        if voiced >= 3 {
            lock.withLock { speechLoud = now }
            signalEndpoint()
        } else if hasPendingText, case .drop = decision {
            // Keep endpoint awake until pending text settles even if VAD just closed.
            signalEndpoint()
        }

        switch decision {
        case .drop:
            // It only finishes a sentence while more sound comes in. Without any, a
            // request waited until its owner spoke again.
            if lock.withLock({ finishing }) { feedAnalyzer(effectivePCM) }
        case .flush(let frames):
            for chunk in frames { feedAnalyzer(chunk) }
            signalEndpoint()
        case .forward(let chunk):
            feedAnalyzer(chunk)
        }
    }

    private func feedAnalyzer(_ sound: Data) {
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
        let (settle, endpoint): (CheckedContinuation<Void, Never>?, CheckedContinuation<Void, Never>?) = lock.withLock {
            ended = true
            defer { settleWaiter = nil; endpointWaiter = nil }
            return (settleWaiter, endpointWaiter)
        }
        settle?.resume()
        endpoint?.resume()
        microphone.send = nil
        microphone.sendReference = nil
        aec.clearReference()
        vad.reset()
        input?.finish()
        feed?.finish()
        work.forEach { $0.cancel() }
        let analyzer = analyzer
        Task { await analyzer?.cancelAndFinishNow() }
    }
}
