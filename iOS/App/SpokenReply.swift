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
    /// When the better voice's last sound ends.
    private var until = 0.0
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
    private var speaking: Bool { synthesizer.isSpeaking || now < until }
    /// Nothing leaks back into the microphone from these.
    private static var inEar: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        return !outputs.isEmpty && outputs.allSatisfy { [.headphones, .bluetoothHFP, .bluetoothLE].contains($0) }
    }

    /// Kind and quality of the output, for the report. Never a device's name.
    private static var output: String {
        let session = AVAudioSession.sharedInstance()
        let kinds = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
        return "\(kinds.isEmpty ? "no output" : kinds) at \(Int(session.sampleRate)) Hz"
    }

    /// Called when playback becomes available and again after interruptions.
    func prepare() {
        guard !systemSpeech, SpeechChoice.aloud,
              engine?.isRunning != true || player?.isPlaying != true else { return }
        // A stopped engine can restart and still play nothing. Use a new one.
        engine?.mainMixerNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        player = nil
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
        BetterVoice.shared.warm()
    }
    /// The call is over.
    func finish() {
        stop()
        engine?.mainMixerNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        player = nil
    }

    func say(_ text: String) {
        guard SpeechChoice.aloud else { return }
        prepare()
        if !systemSpeech && (engine?.isRunning != true || player?.isPlaying != true) {
            begin(systemSpeech: true)
        }
        // An answer that grew carries on. A new one replaces the old.
        let more = speaking && !voiced.isEmpty && text.hasPrefix(voiced)
        let words = (more ? String(text.dropFirst(voiced.count)) : text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        turn?.cancel()
        if !more { hush() }
        // A system-managed voice may be using a different output route.
        let inEar = !systemSpeech && Self.inEar, open = inEar || SpeechChoice.open
        feedRef.withLock { $0 = !inEar }
        microphone.speaking(muted: !open)
        // Asked, not told, when it ends. A missed callback would leave
        // Skydive deaf for the rest of the call.
        turn = Task { [weak self] in
            guard let self else { return }
            let start = now, language = Self.language(of: words)
            var better = false, thought = 0.0, held = [Float]()
            // Plays while the rest is still being made.
            @MainActor func out() {
                if !better { better = true; thought = now - start; voiced = text }
                play(held)
                held = []
            }
            if !systemSpeech, ThermalEnvelope.shared.policy.allowNeuralTTS,
               let pieces = await BetterVoice.shared.sound(for: words, language: language) {
                do {
                    for try await piece in pieces {
                        guard !Task.isCancelled else { return }
                        held += piece
                        // Buffer 160 ms first so playback starts briskly without stuttering.
                        if better || held.count >= 3_840 { out() }
                    }
                } catch {}
                guard !Task.isCancelled else { return }
                if !held.isEmpty { out() }
            }
            guard !Task.isCancelled else { return }
            if !better {
                thought = now - start
                let utterance = AVSpeechUtterance(string: words)
                utterance.voice = voice(for: language)
                synthesizer.speak(utterance)
            }
            voiced = text
            // Longer than any voice needs, in case one never says it is done.
            let limit = max(until, now + 3 + 0.3 * Double(text.count))
            repeat { do { try await Task.sleep(for: .milliseconds(80)) } catch { return } }
                while now - start < thought + 0.5 || (speaking && now < limit)
            // The room still echoes for a moment.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            feedRef.withLock { $0 = false }
            voiced = ""
            onSpoken?(String(format: "%.1f s · %@ voice after %d ms · %@ · microphone %@ · %@", now - start - thought, better ? "better" : "basic",
                             Int(thought * 1000), Self.output, open ? "open" : "paused", microphone.listening()))
        }
    }

    func stop() {
        turn?.cancel()
        turn = nil
        hush()
        _ = microphone.listening()
    }
    private func hush() {
        feedRef.withLock { $0 = false }
        voiced = ""
        if now < until {
            until = 0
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
        guard let player, let buffer = AVAudioPCMBuffer(pcmFormat: Self.sound, frameCapacity: AVAudioFrameCount(sound.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        sound.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: sound.count) }
        player.scheduleBuffer(buffer, completionHandler: nil)
        until = max(until, now) + Double(sound.count) / Self.sound.sampleRate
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
