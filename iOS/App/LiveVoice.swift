import Foundation

/// Turns the shared microphone into what a service takes, in pieces of 20 ms.
final class LiveVoice: VoiceInput, @unchecked Sendable {
    private let lock = NSLock()
    private var on = false, stopped = false
    private var piece = [Int16]()
    private var sum: Int32 = 0, taken: Int32 = 0
    private let every: Int32, whole: Int
    init(rate: Int) {
        every = Int32(48_000 / rate)
        whole = rate / 50
        piece.reserveCapacity(whole)
    }
    /// How loud the room is without a voice (mean absolute amplitude). It falls
    /// at once and rises slowly. The first half second sets it.
    private var room = 0.0, measured = 0
    private var delivered: UInt = 0, dropped: UInt = 0, loud = 0.0
    private var output: ((Data) -> Void)?
    private var referenceOutput: (([Float], Double) -> Void)?

    var send: ((Data) -> Void)? {
        get { lock.withLock { output } }
        set { lock.withLock { output = newValue } }
    }
    var sendReference: (([Float], Double) -> Void)? {
        get { lock.withLock { referenceOutput } }
        set { lock.withLock { referenceOutput = newValue } }
    }
    func pushPlaybackReference(_ samples: [Float], sampleRate: Double) {
        let sink = lock.withLock { referenceOutput }
        sink?(samples, sampleRate)
    }
    var enabled: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue && !stopped; if !on { piece.removeAll(keepingCapacity: true); sum = 0; taken = 0 } } }
    }
    func stop() { lock.withLock { on = false; stopped = true; output = nil; referenceOutput = nil; piece.removeAll() } }
    var deliveredFrames: UInt { lock.withLock { delivered } }
    var droppedFrames: UInt { lock.withLock { dropped } }
    func lost(_ frames: UInt) { lock.withLock { dropped += frames } }
    /// When something was last loud enough to be speech.
    var lastLoud: Double { lock.withLock { loud } }

    func pushPCM(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        let (first, more, sink): (Data?, [Data]?, ((Data) -> Void)?) = lock.withLock {
            guard on, let sink = output else { return (nil, nil, nil) }
            var first: Data?
            var more: [Data]?
            var peak: Int32 = 0
            var absSum: Int64 = 0

            pcm.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                // Fast path: 48 kHz -> 16 kHz (3:1) aligned 20 ms slice (960 -> 320 samples).
                if every == 3, piece.isEmpty, taken == 0, count == whole * 3 {
                    var chunk = Data(count: whole * 2)
                    chunk.withUnsafeMutableBytes { outRaw in
                        guard let dst = outRaw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                        var srcIndex = 0
                        for i in 0..<whole {
                            let s0 = Int32(Int16(littleEndian: base[srcIndex]))
                            let s1 = Int32(Int16(littleEndian: base[srcIndex + 1]))
                            let s2 = Int32(Int16(littleEndian: base[srcIndex + 2]))
                            srcIndex += 3
                            let a0 = s0 < 0 ? -s0 : s0
                            let a1 = s1 < 0 ? -s1 : s1
                            let a2 = s2 < 0 ? -s2 : s2
                            if a0 > peak { peak = a0 }
                            if a1 > peak { peak = a1 }
                            if a2 > peak { peak = a2 }
                            absSum += Int64(a0 + a1 + a2)
                            dst[i] = Int16(clamping: (s0 + s1 + s2) / 3).littleEndian
                        }
                    }
                    first = chunk
                } else {
                    for i in 0..<count {
                        let value = Int32(Int16(littleEndian: base[i]))
                        let mag = value < 0 ? -value : value
                        if mag > peak { peak = mag }
                        absSum += Int64(mag)
                        sum += value
                        taken += 1
                        guard taken == every else { continue }
                        piece.append(Int16(clamping: sum / every).littleEndian)
                        sum = 0
                        taken = 0
                        if piece.count == whole {
                            let chunk = piece.withUnsafeBufferPointer { Data(buffer: $0) }
                            if first == nil {
                                first = chunk
                            } else {
                                if more == nil { more = [] }
                                more?.append(chunk)
                            }
                            piece.removeAll(keepingCapacity: true)
                        }
                    }
                }
            }

            // A steady fan has low-variance mean energy, while speech rises cleanly above it
            // and drops off right as the voice ends without trailing breath holding `loud` high.
            if peak > 0 {
                let mean = Double(absSum) / Double(count)
                if measured < 25 {
                    measured += 1
                    room += (mean - room) / Double(measured)
                } else {
                    room = mean < room ? room * 0.8 + mean * 0.2 : min(room * 1.004, mean)
                }
                let meanFloor = min(max(38.0, room * 1.22), 1450.0)
                let peakFloor = min(max(200.0, room * 2.5), 4800.0)
                if mean > meanFloor, Double(peak) > peakFloor {
                    loud = ProcessInfo.processInfo.systemUptime
                }
            }
            delivered += UInt(count)
            return (first, more, sink)
        }
        guard let sink else { return }
        if let first { sink(first) }
        if let more { more.forEach(sink) }
    }
}
