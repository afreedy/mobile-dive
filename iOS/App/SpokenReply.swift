import AVFAudio
import Foundation
import NaturalLanguage
import os

/// Reads Skydive's answers out loud, with the better voice or the phone's own.
/// A call started in the background may have no app-managed audio session.
/// In that case iOS routes the synthesizer's speech independently.
/// The shared microphone has no echo cancelling. Skydive hears the voice too,
/// unless its owner chose to pause the microphone until it has finished.
@MainActor final class SpokenReply {
    private var synthesizer = SpokenReply.fresh()
    private var systemSpeech = false
    private let microphone: MicRoute
    private var voices = [String: AVSpeechSynthesisVoice]()
    private var turn: Task<Void, Never>?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private static let sound = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    /// Thread-safe gate telling the real-time mixer tap whether to feed AEC reference audio.
    private let feedRef = OSAllocatedUnfairLock(initialState: false)
    /// The better voice's sound for this answer, and how much of it was really
    /// heard. A clock can't tell: iOS may stop the engine at any time.
    private var track = [Float]()
    private struct Heard {
        var run = 0, samples = 0
        /// Since when sound has been playing without a gap, and what was heard before.
        var since = 0.0, before = 0
        /// An engine that stops reports all it still held as played. Nothing plays
        /// faster than time passes, so that doesn't count.
        mutating func add(_ count: Int, at now: Double) {
            if samples + count <= before + Int((now - since) * 24_000) { samples += count }
        }
        mutating func start(at now: Double) { since = now; before = samples }
    }
    private let heard = OSAllocatedUnfairLock(initialState: Heard())
    private var played: Int { min(track.count, heard.withLock { $0.samples }) }
    private var began = 0.0
    private var restarts = 0
    private var changes: NSObjectProtocol?
    /// What has been handed to a voice since the last silence.
    private var voiced = ""
    /// Seconds and sound levels, for the report. Never the words.
    var onSpoken: ((String) -> Void)?

    init(_ microphone: MicRoute) {
        self.microphone = microphone
    }
    private static func fresh(systemSpeech: Bool = false) -> AVSpeechSynthesizer {
        let next = AVSpeechSynthesizer()
        next.usesApplicationAudioSession = !systemSpeech
        return next
    }
    @discardableResult func begin(systemSpeech: Bool) -> Bool {
        if self.systemSpeech != systemSpeech {
            self.systemSpeech = systemSpeech
            synthesizer = Self.fresh(systemSpeech: systemSpeech)
        }
        prepare()
        return !systemSpeech && engine?.isRunning == true && player?.isPlaying == true
    }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    /// An answer is being read out. Never longer than any voice needs.
    var talking: Bool { !voiced.isEmpty }
    private var speaking: Bool { synthesizer.isSpeaking || played < track.count }
    /// Nothing leaks back into the microphone from these.
    private static var inEar: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        return !outputs.isEmpty && outputs.allSatisfy { [.headphones, .bluetoothHFP, .bluetoothLE].contains($0) }
    }

    /// Kind and quality of the output, for the report. Never a device's name.
    private static var output: String {
        let session = AVAudioSession.sharedInstance()
        let kinds = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
        let kind = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        return "\(kinds.isEmpty ? "no output" : kinds) at \(Int(session.sampleRate)) Hz \(kind)/\(mode) volume \(Int(session.outputVolume * 100))"
    }

    /// Called when playback becomes available and again after interruptions.
    func prepare() {
        guard !systemSpeech, SpeechChoice.aloud,
              engine?.isRunning != true || player?.isPlaying != true else { return }
        // A stopped engine can restart and still play nothing. Use a new one.
        silence()
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        do {
            try engine.connectNode(player, to: engine.mainMixerNode, format: Self.sound)
            // Tap the real-time mixer output so the AEC reference buffer stays time-aligned
            // with actual speaker playback (1x speed) instead of faster-than-realtime synthesis.
            let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
            if mixerFormat.sampleRate > 0, mixerFormat.channelCount > 0 {
                let mic = self.microphone
                let refGate = self.feedRef
                engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                    guard refGate.withLock({ $0 }) else { return }
                    let frames = Int(buffer.frameLength)
                    guard frames > 0, let channel = buffer.floatChannelData?[0] else { return }
                    var peak: Float = 0
                    for i in 0..<frames {
                        let mag = abs(channel[i])
                        if mag > peak { peak = mag }
                    }
                    guard peak > 1e-4 else { return }
                    let samples = Array(UnsafeBufferPointer(start: channel, count: frames))
                    mic.reference(samples, sampleRate: buffer.format.sampleRate)
                }
            }
            try engine.start()
            try player.playAudio()
        } catch {
            engine.mainMixerNode.removeTap(onBus: 0)
            engine.stop()
            return
        }
        self.engine = engine
        self.player = player
        // Another output or sample rate stops the engine, often in the middle of an answer.
        changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.renew()
            }
        }
        BetterVoice.shared.warm()
        // What wasn't heard yet of the answer goes on here.
        let rest = Array(track[played...])
        if !rest.isEmpty {
            let from = now
            heard.withLock { $0.start(at: from) }
            schedule(rest)
        }
    }
    /// Lets go of the engine. Sounds it still held don't count as heard.
    private func silence() {
        let kept = played
        heard.withLock { $0.run += 1; $0.samples = kept }
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = nil
        engine?.mainMixerNode.removeTap(onBus: 0)
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
    }
    /// A new engine, going on where the last one was cut off.
    private func renew() {
        if played < track.count { restarts += 1 }
        silence()
        prepare()
    }
    /// The call is over.
    func finish() {
        stop("call over")
        silence()
    }

    func say(_ text: String) {
        guard SpeechChoice.aloud else { return }
        prepare()
        // An answer that grew carries on. A new one replaces the old.
        let more = speaking && !voiced.isEmpty && text.hasPrefix(voiced)
        let words = (more ? String(text.dropFirst(voiced.count)) : text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        turn?.cancel()
        if !more { hush("new answer") }
        // A system-managed voice may be using a different output route.
        let inEar = !systemSpeech && Self.inEar, open = inEar || SpeechChoice.open
        feedRef.withLock { $0 = !inEar }
        microphone.speaking(muted: !open)
        // Asked, not told, when it ends. A missed callback would leave
        // Skydive deaf for the rest of the call.
        turn = Task { [weak self] in
            guard let self else { return }
            let start = now, language = Self.language(of: words), before = track.count
            began = start
            var better = false, thought = 0.0, held = [Float]()
            // Plays while the rest is still being made.
            @MainActor func out() {
                if !better { better = true; thought = now - start; voiced = text }
                play(held)
                held = []
            }
            var whole = true
            if !systemSpeech, engine != nil, ThermalEnvelope.shared.policy.allowNeuralTTS,
               let pieces = await BetterVoice.shared.sound(for: words, language: language) {
                do {
                    for try await piece in pieces {
                        guard !Task.isCancelled else { return }
                        held += piece
                        // Buffer 160 ms first so playback starts briskly without stuttering.
                        if better || held.count >= 3_840 { out() }
                    }
                } catch { whole = false }
                guard !Task.isCancelled else { return }
                if !held.isEmpty { out() }
            }
            guard !Task.isCancelled else { return }
            voiced = text
            if !better {
                thought = now - start
                read(words, language)
            }
            // Longer than any voice needs, in case one never says it is done.
            let limit = now + 5 + 0.3 * Double(text.count) + Double(track.count - played) / Self.sound.sampleRate
            var last = played, moved = now
            repeat {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                if played != last { last = played; moved = now }
                // The engine can claim to run and play nothing. Headphones may take a moment.
                guard played < track.count, now - moved > 1.2 else { continue }
                moved = now
                if restarts < 3 { renew() }
                if restarts >= 3 || engine == nil {
                    let left = Self.left(of: words, after: played - before)
                    silence()
                    track = []
                    heard.withLock { $0.samples = 0 }
                    read(left, language)
                    whole = true
                }
            } while now - start < thought + 0.5 || (speaking && now < limit)
            // The better voice gave up halfway, so the phone's own reads the rest.
            if better, !whole {
                let left = Self.left(of: words, after: track.count - before)
                if left.count > 12 {
                    read(left, language)
                    repeat { do { try await Task.sleep(for: .milliseconds(80)) } catch { return } } while synthesizer.isSpeaking && now < limit
                }
            }
            // The room still echoes for a moment.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            feedRef.withLock { $0 = false }
            microphone.clearReference()
            voiced = ""
            track = []
            heard.withLock { $0.samples = 0 }
            let again = restarts > 0 ? " · output restarted \(restarts)x" : ""
            restarts = 0
            onSpoken?(String(format: "%.1f s · %@ voice after %d ms · %@ · microphone %@ · %@", now - start - thought, better ? "better" : "basic",
                             Int(thought * 1000), Self.output, open ? "open" : "paused", microphone.listening()) + again)
        }
    }
    /// The phone's own voice. Without an engine the app's sound may not work
    /// either, so then iOS plays it by itself. The next answer tries again.
    private func read(_ words: String, _ language: String) {
        guard !words.isEmpty else { return }
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        synthesizer = Self.fresh(systemSpeech: systemSpeech || engine == nil)
        let utterance = AVSpeechUtterance(string: words)
        utterance.voice = voice(for: language)
        synthesizer.speak(utterance)
    }
    /// About what is still to be said after so much sound. Rather a word twice than one missing.
    static func left(of words: String, after samples: Int) -> String {
        let done = Int(Double(max(0, samples)) / sound.sampleRate * 12)
        guard done > 0 else { return words }
        guard done < words.count else { return "" }
        let head = words.prefix(done)
        guard let space = head.lastIndex(where: \.isWhitespace) else { return words }
        return words[space...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `why` is a fixed word for the report.
    func stop(_ why: String = "stopped") {
        turn?.cancel()
        turn = nil
        hush(why)
        _ = microphone.listening()
    }
    private func hush(_ why: String) {
        feedRef.withLock { $0 = false }
        if !voiced.isEmpty { onSpoken?(String(format: "cut off after %.1f s · %@ · %@", now - began, why, Self.output)) }
        voiced = ""
        let unheard = played < track.count
        track = []
        restarts = 0
        // Stopping also reports the sounds that were never heard.
        heard.withLock { $0.run += 1; $0.samples = 0 }
        if unheard {
            player?.stop()
            try? player?.playAudio()
        }
        microphone.clearReference()
        if synthesizer.isSpeaking {
            // One that is cut off and spoken to again can claim to be
            // speaking for good. Start over with another.
            synthesizer.stopSpeaking(at: .immediate)
            synthesizer = Self.fresh(systemSpeech: systemSpeech)
        }
    }
    private func play(_ sound: [Float]) {
        guard !sound.isEmpty else { return }
        let from = now
        if played == track.count { heard.withLock { $0.start(at: from) } }
        track += sound
        schedule(sound)
    }
    /// In short pieces, so that little is repeated when the engine has to restart.
    private func schedule(_ sound: [Float]) {
        guard let player else { return }
        let run = heard.withLock { $0.run }
        for start in stride(from: 0, to: sound.count, by: 2_400) {
            let count = min(2_400, sound.count - start)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.sound, frameCapacity: AVAudioFrameCount(count)) else { return }
            buffer.frameLength = buffer.frameCapacity
            sound.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress! + start, count: count) }
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [heard] _ in
                heard.withLock { if $0.run == run { $0.add(count, at: ProcessInfo.processInfo.systemUptime) } }
            }
        }
    }

    /// Such as "en". A few words aren't enough to tell, so those are the owner's.
    private static func language(of text: String) -> String {
        let home = Locale.preferredLanguages.first ?? "en-US"
        let guess = text.count < 12 ? nil : NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
        return String((guess ?? home).prefix { $0 != "-" })
    }
    /// The best voice of the phone's own for a language.
    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        if let known = voices[language] { return known }
        let home = Locale.preferredLanguages.first ?? "en-US"
        let found = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.prefix { $0 != "-" } == language && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let local = found.contains { $0.language == home } ? home : found.first?.language
        let better = found.filter { $0.quality != .default }
            .max { ($0.quality.rawValue, $0.language == local ? 1 : 0) < ($1.quality.rawValue, $1.language == local ? 1 : 0) }
        let chosen = better ?? local.flatMap(AVSpeechSynthesisVoice.init(language:))
        voices[language] = chosen
        return chosen
    }
}
