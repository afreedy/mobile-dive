import Accelerate
import Foundation
import os

/// Lightweight Accelerate-powered reference-aware Acoustic Echo Canceller (NLMS + Double-Talk Detector).
/// Removes Kestrel's own speaker TTS output from the shared SCStream microphone before VAD/ASR so
/// Kestrel's own voice stops burning ASR cycles while still permitting instant near-end barge-in.
final class EchoCanceller: @unchecked Sendable {
    private static let sampleRate = 16_000
    private static let filterTaps = 64
    private static let maxLagSamples = 2_400 // 150 ms max acoustic + playback buffer delay
    private static let ringCapacity = 24_000 // 1.5 s of 16 kHz far-end reference

    private struct State {
        var refRing = [Float](repeating: 0, count: EchoCanceller.ringCapacity)
        var refWrite = 0
        var refCount = 0
        /// When the sound handed over so far has been played, and when its echo has died down.
        var refPlayedAt = 0.0
        var refActiveUntil = 0.0
        var weights = [Float](repeating: 0, count: EchoCanceller.filterTaps)
        var estimatedLag = 480 // 30 ms default acoustic delay
        var lagLocked = false
        var lagChecks = 0
        var refEnergySmooth: Float = 0
        var micEnergySmooth: Float = 0
        var doubleTalkStreak = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    struct Result: Sendable {
        /// True when TTS reference was active and AEC ran on this frame.
        let active: Bool
        /// True when near-end user speech (barge-in) was detected above residual echo.
        let doubleTalk: Bool
        /// Post-AEC residual RMS (normalized 0...1).
        let residualRMS: Float
        /// Estimated echo return loss enhancement in dB (>0 means echo was cancelled).
        let erleDB: Float
    }

    var isReferenceActive: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { now <= $0.refActiveUntil }
    }

    /// Push far-end TTS playback PCM (Float32 mono) into the reference buffer.
    /// Downsamples 24 kHz (FluidAudio) or arbitrary sample rates to 16 kHz.
    func pushReference(_ samples: [Float], sampleRate: Double, at now: Double = ProcessInfo.processInfo.systemUptime) {
        guard !samples.isEmpty, sampleRate > 0 else { return }
        let resampled: [Float]
        if abs(sampleRate - Double(Self.sampleRate)) < 1.0 {
            resampled = samples
        } else {
            let ratio = sampleRate / Double(Self.sampleRate)
            let outCount = max(1, Int(Double(samples.count) / ratio))
            var out = [Float](repeating: 0, count: outCount)
            let lastIdx = samples.count - 1
            for i in 0..<outCount {
                let pos = Double(i) * ratio
                let idx = min(lastIdx, Int(pos))
                let next = min(lastIdx, idx + 1)
                let frac = Float(pos - Double(idx))
                out[i] = samples[idx] + (samples[next] - samples[idx]) * frac
            }
            resampled = out
        }
        let duration = Double(resampled.count) / Double(Self.sampleRate)
        lock.withLock { s in
            for sample in resampled {
                s.refRing[s.refWrite] = sample
                s.refWrite = (s.refWrite + 1) % Self.ringCapacity
            }
            s.refCount = min(Self.ringCapacity, s.refCount + resampled.count)
            // Keep echo tail window slightly past scheduled audio end for room reverberation.
            // Counted once, after the last piece. Added to every piece, it kept the owner
            // unheard for many seconds after each reply.
            s.refPlayedAt = max(s.refPlayedAt, now) + duration
            s.refActiveUntil = s.refPlayedAt + 0.35
        }
    }

    /// Reset reference state when playback stops or barge-in cuts off TTS.
    func clearReference() {
        lock.withLock { s in
            s.refPlayedAt = 0
            s.refActiveUntil = 0
            s.refCount = 0
            s.refEnergySmooth = 0
            s.lagLocked = false
            s.lagChecks = 0
            s.doubleTalkStreak = 0
        }
    }

    /// Runs NLMS echo cancellation in-place on a 16 kHz mono Float32 mic frame (typically 320 samples / 20 ms).
    /// When TTS is inactive, returns immediately with zero filtering overhead.
    func processMic(_ mic: inout [Float], at now: Double = ProcessInfo.processInfo.systemUptime) -> Result {
        let n = mic.count
        guard n > 0 else { return Result(active: false, doubleTalk: false, residualRMS: 0, erleDB: 0) }
        var preRMSVar: Float = 0
        vDSP_rmsqv(mic, 1, &preRMSVar, vDSP_Length(n))
        let preRMS = preRMSVar
        let inputMic = mic

        let (result, cleaned): (Result, [Float]?) = lock.withLock { s in
            guard now <= s.refActiveUntil, s.refCount >= n + Self.filterTaps else {
                return (Result(active: false, doubleTalk: false, residualRMS: preRMS, erleDB: 0), nil)
            }

            // Copy linear reference tail for fast vDSP correlation and NLMS.
            let span = min(s.refCount, n + Self.maxLagSamples + Self.filterTaps)
            var refTail = [Float](repeating: 0, count: span)
            let start = (s.refWrite - span + Self.ringCapacity) % Self.ringCapacity
            if start + span <= Self.ringCapacity {
                for i in 0..<span { refTail[i] = s.refRing[start + i] }
            } else {
                let firstPart = Self.ringCapacity - start
                for i in 0..<firstPart { refTail[i] = s.refRing[start + i] }
                for i in 0..<(span - firstPart) { refTail[firstPart + i] = s.refRing[i] }
            }

            // Coarse delay estimation on first few frames (32-sample / 2 ms stride).
            if !s.lagLocked && s.lagChecks < 6 && span >= n + Self.filterTaps + 64 {
                s.lagChecks += 1
                let maxSearch = min(Self.maxLagSamples, span - n - Self.filterTaps)
                var bestCorr: Float = 0
                var bestLag = s.estimatedLag
                var refNormSq: Float = 0
                for lag in stride(from: 64, through: max(64, maxSearch), by: 32) {
                    let offset = span - n - lag
                    guard offset >= 0 else { continue }
                    var dot: Float = 0
                    refTail.withUnsafeBufferPointer { rBuf in
                        inputMic.withUnsafeBufferPointer { mBuf in
                            vDSP_dotpr(mBuf.baseAddress!, 1, rBuf.baseAddress! + offset, 1, &dot, vDSP_Length(n))
                            vDSP_svesq(rBuf.baseAddress! + offset, 1, &refNormSq, vDSP_Length(n))
                        }
                    }
                    let score = abs(dot) / max(1e-5, sqrt(refNormSq))
                    if score > bestCorr {
                        bestCorr = score
                        bestLag = lag
                    }
                }
                if bestCorr > 0.015 {
                    s.estimatedLag = bestLag
                    s.lagLocked = true
                }
            }

            let lag = min(s.estimatedLag, max(0, span - n - Self.filterTaps))
            let refBase = max(Self.filterTaps, span - n - lag)
            var refRMS: Float = 0
            refTail.withUnsafeBufferPointer { rBuf in
                vDSP_rmsqv(rBuf.baseAddress! + refBase, 1, &refRMS, vDSP_Length(min(n, span - refBase)))
            }
            s.refEnergySmooth = s.refEnergySmooth * 0.75 + refRMS * 0.25
            s.micEnergySmooth = s.micEnergySmooth * 0.75 + preRMS * 0.25

            // Double-talk detector (Geigel-inspired energy ratio): freeze NLMS adaptation
            // when near-end speech dominates speaker playback.
            let strongPreDoubleTalk = s.refEnergySmooth > 0.002 && preRMS > max(0.11, s.refEnergySmooth * 1.90)
            let moderatePreDoubleTalk = s.refEnergySmooth > 0.002 && preRMS > max(0.055, s.refEnergySmooth * 1.45)
            let freezeAdapt = strongPreDoubleTalk || moderatePreDoubleTalk

            // Run 64-tap NLMS filter across the 20 ms frame.
            let taps = Self.filterTaps
            let mu: Float = 0.22
            let eps: Float = 1e-4
            var xVec = [Float](repeating: 0, count: taps)
            var errorOut = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let idx = refBase + i
                guard idx >= taps && idx < span else {
                    errorOut[i] = inputMic[i]
                    continue
                }
                for k in 0..<taps { xVec[k] = refTail[idx - k] }
                var yHat: Float = 0
                vDSP_dotpr(s.weights, 1, xVec, 1, &yHat, vDSP_Length(taps))
                let err = inputMic[i] - yHat
                errorOut[i] = err
                if !freezeAdapt {
                    var power: Float = 0
                    vDSP_svesq(xVec, 1, &power, vDSP_Length(taps))
                    var step = (mu * err) / (power + eps)
                    vDSP_vsma(xVec, 1, &step, s.weights, 1, &s.weights, 1, vDSP_Length(taps))
                }
            }

            var postRMS: Float = 0
            vDSP_rmsqv(errorOut, 1, &postRMS, vDSP_Length(n))
            let erleDB = preRMS > 1e-6 && postRMS > 1e-6 ? 20.0 * log10(preRMS / postRMS) : 0
            let useCleaned = postRMS < preRMS
            let effectiveRMS = useCleaned ? postRMS : preRMS

            // Only trust post-AEC residual once the NLMS filter has locked lag and achieved real
            // cancellation (>= 3.5 dB ERLE), and require 3 consecutive frames (60 ms) for moderate
            // double-talk so Kestrel's own speaker output never self-triggers barge-in.
            let convergedResidual = s.lagLocked && erleDB >= 3.5 && effectiveRMS > max(0.055, s.refEnergySmooth * 0.72)
            if strongPreDoubleTalk {
                s.doubleTalkStreak = 3
            } else if moderatePreDoubleTalk || convergedResidual {
                s.doubleTalkStreak += 1
            } else {
                s.doubleTalkStreak = 0
            }
            let doubleTalk = s.doubleTalkStreak >= 3
            return (Result(active: true, doubleTalk: doubleTalk, residualRMS: effectiveRMS, erleDB: erleDB), useCleaned ? errorOut : nil)
        }
        if let cleaned { mic = cleaned }
        return result
    }
}

/// Lightweight energy + zero-crossing VAD with a 300 ms pre-roll ring buffer.
/// Gates `SpeechAnalyzer` during silence and pure TTS echo so ASR only runs when speech occurs.
final class VoiceActivityGate: @unchecked Sendable {
    enum Decision {
        /// Silence or pure echo: frame buffered into pre-roll only, NOT fed to ASR.
        case drop
        /// Speech onset: flush pre-roll buffer + current frame into ASR so first syllables aren't clipped.
        case flush([Data])
        /// Speech or short hangover tail: forward frame to ASR.
        case forward(Data)
    }

    struct Stats: Equatable, Sendable {
        var gatedFrames: UInt = 0
        var forwardedFrames: UInt = 0
        var transitions: UInt = 0
    }

    private enum Mode { case gated, active, hangover }

    private let preRollLimit: Int
    private let hangoverLimit: Int
    private let lock = NSLock()

    private var mode: Mode = .gated
    private var preRoll = [Data]()
    private var onsetStreak = 0
    private var hangoverLeft = 0
    private var noiseMean = 0.0
    private var measured = 0
    private var stats = Stats()

    /// Defaults: 15 frames (300 ms) pre-roll, 26 frames (520 ms) hangover at 20 ms/frame.
    init(preRollFrames: Int = 15, hangoverFrames: Int = 26) {
        self.preRollLimit = max(1, preRollFrames)
        self.hangoverLimit = max(4, hangoverFrames)
        self.preRoll.reserveCapacity(self.preRollLimit + 1)
    }

    var currentStats: Stats { lock.withLock { stats } }
    var isOpen: Bool { lock.withLock { mode != .gated } }

    func reset() {
        lock.withLock {
            mode = .gated
            preRoll.removeAll(keepingCapacity: true)
            onsetStreak = 0
            hangoverLeft = 0
        }
    }

    /// Analyze a 16 kHz Int16 mono 20 ms frame (or echo-cleaned Float32 samples) and decide
    /// whether to gate it or pass it to `SpeechAnalyzer`.
    func process(pcm16: Data, aec: EchoCanceller.Result? = nil, forceOpen: Bool = false) -> (decision: Decision, speechDetected: Bool) {
        let count = pcm16.count / 2
        guard count > 0 else { return (.drop, false) }

        var absSum: Int64 = 0
        var peak: Int32 = 0
        var crossings = 0
        pcm16.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            var prevSign = Int16(littleEndian: ptr[0]) >= 0
            for i in 0..<count {
                let s = Int32(Int16(littleEndian: ptr[i]))
                let mag = s < 0 ? -s : s
                absSum += Int64(mag)
                if mag > peak { peak = mag }
                let sign = s >= 0
                if sign != prevSign {
                    crossings += 1
                    prevSign = sign
                }
            }
        }
        let mean = Double(absSum) / Double(count)
        let zcr = Double(crossings) / Double(count)

        return lock.withLock {
            // Update adaptive room noise floor (fast downward tracking, slow upward drift).
            // Never raise noise floor during active speech or TTS playback.
            let aecEchoOnly = (aec?.active == true) && (aec?.doubleTalk == false)
            if measured < 20 {
                measured += 1
                noiseMean += (mean - noiseMean) / Double(measured)
            } else if mode == .gated && !aecEchoOnly {
                noiseMean = mean < noiseMean ? noiseMean * 0.82 + mean * 0.18 : min(noiseMean * 1.003, mean)
            } else if mean < noiseMean {
                noiseMean = noiseMean * 0.85 + mean * 0.15
            }

            // Sensitive enough for soft / across-the-room speech (~600 peak), robust over steady fan noise.
            let meanThreshold = min(max(26.0, noiseMean * 1.18), 1_350.0)
            let peakThreshold = min(max(130.0, noiseMean * 2.2), 4_200.0)
            let voiceBandZCR = zcr >= 0.008 && zcr <= 0.65
            let rawSpeech = mean > meanThreshold && Double(peak) > peakThreshold && voiceBandZCR

            // When AEC is actively cancelling Kestrel's own speaker TTS, require double-talk to open.
            let speechNow: Bool
            if let aec, aec.active {
                speechNow = aec.doubleTalk
            } else {
                speechNow = rawSpeech
            }

            switch mode {
            case .gated:
                if speechNow || forceOpen {
                    onsetStreak += 1
                    let strongOnset = Double(peak) > peakThreshold * 1.35 || (aec?.doubleTalk == true) || forceOpen
                    if strongOnset || onsetStreak >= 2 {
                        mode = .active
                        onsetStreak = 0
                        hangoverLeft = hangoverLimit
                        stats.transitions += 1
                        var batch = preRoll
                        preRoll.removeAll(keepingCapacity: true)
                        batch.append(pcm16)
                        stats.forwardedFrames += UInt(batch.count)
                        return (.flush(batch), speechNow)
                    }
                } else {
                    onsetStreak = 0
                }
                if preRoll.count >= preRollLimit { preRoll.removeFirst() }
                preRoll.append(pcm16)
                stats.gatedFrames += 1
                return (.drop, false)

            case .active:
                if speechNow || forceOpen {
                    hangoverLeft = hangoverLimit
                    stats.forwardedFrames += 1
                    return (.forward(pcm16), speechNow)
                }
                mode = .hangover
                hangoverLeft -= 1
                stats.forwardedFrames += 1
                return (.forward(pcm16), false)

            case .hangover:
                if speechNow || forceOpen {
                    mode = .active
                    hangoverLeft = hangoverLimit
                    stats.forwardedFrames += 1
                    return (.forward(pcm16), speechNow)
                }
                if hangoverLeft > 0 {
                    hangoverLeft -= 1
                    stats.forwardedFrames += 1
                    return (.forward(pcm16), false)
                }
                mode = .gated
                onsetStreak = 0
                if preRoll.count >= preRollLimit { preRoll.removeFirst() }
                preRoll.append(pcm16)
                stats.gatedFrames += 1
                return (.drop, false)
            }
        }
    }
}
