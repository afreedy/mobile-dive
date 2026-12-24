import AVFoundation
import Foundation

// Recorded speech through the real listening code, at the speed it was spoken:
// near, soft, and over a fan. Nothing is played and nothing leaves this Mac.
// It needs Apple's speech files, so it isn't part of the offline suites.
struct FlightFault: Error { static func service(_ words: String, by: String) -> Self { print(words); return Self() } }

@main struct EarsCheck {
    static let said = ["turn on dark mode", "how much storage do i have left", "open maps"]
    static func main() async throws {
        let files = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        let voices = try files.map { url -> [Double] in
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)).map(Double.init)
            let peak = samples.map(abs).max()!
            return samples.map { $0 / peak }
        }
        let cases: [(String, Double, Double)] = [("near", 9000, 40), ("across the room", 1500, 40), ("soft", 600, 30), ("over a fan", 7000, 1600), ("over a loud fan", 9000, 3000)]
        var bad = 0
        await withTaskGroup(of: Int.self) { group in
            for (name, peak, noise) in cases { group.addTask { await hear(name, voices, peak, noise) } }
            for await missed in group { bad += missed }
        }
        print(bad == 0 ? "Passed the listening checks" : "\(bad) sentences went missing or came late")
        exit(bad == 0 ? 0 : 1)
    }
    static func hear(_ name: String, _ voices: [[Double]], _ peak: Double, _ noise: Double) async -> Int {
        let voice = LiveVoice(rate: 16_000), ears = LocalEars(voice)
        guard let words = try? await ears.open() else { print("\(name): no speech files"); return 3 }
        voice.enabled = true
        let start = ProcessInfo.processInfo.systemUptime
        final class Got: @unchecked Sendable { let lock = NSLock(); var list = [(Double, String)]() }
        let got = Got()
        let reader = Task { for try await word in words where word.final { let at = ProcessInfo.processInfo.systemUptime - start; got.lock.withLock { got.list.append((at, word.text)) } } }
        // A sentence, then five seconds without a voice.
        var track = [Double](repeating: 0, count: 48_000), ends = [Double]()
        for voice in voices { track += voice; ends.append(Double(track.count) / 48_000); track += [Double](repeating: 0, count: 5 * 48_000) }
        var hum = 0.0
        for from in stride(from: 0, to: track.count - 960, by: 960) {
            let pcm = track[from..<from + 960].map { value -> Int16 in
                hum = hum * 0.6 + Double.random(in: -1...1) * 0.4
                return Int16(clamping: Int(value * peak + hum / 0.8 * noise)).littleEndian
            }
            let wait = start + Double(from) / 48_000 - ProcessInfo.processInfo.systemUptime
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            voice.pushPCM(pcm.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        reader.cancel(); ears.close()
        let list = got.lock.withLock { got.list }
        var missed = 0, lines = [String]()
        for (index, end) in ends.enumerated() {
            let mine = list.filter { $0.0 > (index == 0 ? 0 : ends[index - 1] + 4.9) && $0.0 < end + 4.9 }
            let text = mine.map(\.1).joined(separator: " / "), plain = text.lowercased().filter { $0.isLetter || $0 == " " }
            // Over a loud fan a word may be misread, but it has to arrive in time.
            let fine = mine.count == 1 && (plain == said[index] || noise > 2000) && mine[0].0 - end < 2
            if !fine { missed += 1 }
            lines.append("  \(fine ? "ok  " : "MISS") \(mine.first.map { String(format: "%.1fs", $0.0 - end) } ?? "-") \"\(text)\"")
        }
        print("\(name):\n" + lines.joined(separator: "\n"))
        return missed
    }
}
