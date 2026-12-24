import AVFAudio
import CoreMedia
import Foundation

/// The picker supplies the device's native mic format. WebRTC accepts 48 kHz
/// mono Int16. Confine the resampler to one serial queue to preserve continuity.
final class CaptureAudio {
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                       channels: 1, interleaved: true)!
    private enum Mode { case directInt16, directFloat32, convert }
    private var cachedASBD: AudioStreamBasicDescription?
    private var cachedSource: AVAudioFormat?
    private var mode: Mode = .convert
    private var converter: AVAudioConverter?
    private var input: AVAudioPCMBuffer?
    private var output: AVAudioPCMBuffer?

    enum Failure: Error { case format, copy, conversion }

    private static func sameASBD(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate &&
        a.mFormatID == b.mFormatID &&
        a.mFormatFlags == b.mFormatFlags &&
        a.mBytesPerPacket == b.mBytesPerPacket &&
        a.mFramesPerPacket == b.mFramesPerPacket &&
        a.mBytesPerFrame == b.mBytesPerFrame &&
        a.mChannelsPerFrame == b.mChannelsPerFrame &&
        a.mBitsPerChannel == b.mBitsPerChannel
    }

    func process(_ sample: CMSampleBuffer, send: (Data, Float) -> Void) throws {
        let n = sample.numSamples
        guard n > 0 else { return }
        guard n <= 96_000, let description = sample.formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { throw Failure.format }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { throw Failure.format }

        let source: AVAudioFormat
        if let cachedASBD, let cachedSource, Self.sameASBD(cachedASBD, asbd) {
            source = cachedSource
        } else {
            guard let resolved = AVAudioFormat(streamDescription: asbdPtr),
                  (8_000...192_000).contains(resolved.sampleRate),
                  (1...8).contains(resolved.channelCount) else { throw Failure.format }
            cachedASBD = asbd
            cachedSource = resolved
            source = resolved
            input = nil
            if resolved == target {
                mode = .directInt16
                converter = nil
            } else if resolved.sampleRate == 48_000, resolved.channelCount == 1, resolved.commonFormat == .pcmFormatFloat32 {
                mode = .directFloat32
                converter = nil
            } else {
                mode = .convert
                converter = AVAudioConverter(from: resolved, to: target)
                converter?.primeMethod = .none
            }
        }

        let count = AVAudioFrameCount(n)
        switch mode {
        case .directInt16:
            if (output?.frameCapacity ?? 0) < count {
                output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: count)
            }
            guard let output else { throw Failure.format }
            output.frameLength = count
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(count), into: output.mutableAudioBufferList
            ) == noErr else { throw Failure.copy }
            guard let pcm = output.int16ChannelData?[0] else { throw Failure.conversion }
            emit(pcm, frames: n, send: send)

        case .directFloat32:
            if (input?.frameCapacity ?? 0) < count {
                input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count)
            }
            if (output?.frameCapacity ?? 0) < count {
                output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: count)
            }
            guard let input, let output else { throw Failure.format }
            input.frameLength = count
            output.frameLength = count
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList
            ) == noErr else { throw Failure.copy }
            guard let src = input.floatChannelData?[0], let dst = output.int16ChannelData?[0] else { throw Failure.conversion }
            for offset in stride(from: 0, to: n, by: 960) {
                let len = min(960, n - offset)
                let srcSlice = src + offset
                let dstSlice = dst + offset
                var peak: Int32 = 0
                for i in 0..<len {
                    let x = srcSlice[i]
                    let scaled = x * 32_768
                    let clamped: Int32
                    if scaled >= 32_767 { clamped = 32_767 }
                    else if scaled <= -32_768 { clamped = -32_768 }
                    else if scaled.isNaN { clamped = 0 }
                    else { clamped = Int32(scaled) }
                    dstSlice[i] = Int16(truncatingIfNeeded: clamped).littleEndian
                    let mag = clamped < 0 ? -clamped : clamped
                    if mag > peak { peak = mag }
                }
                send(Data(bytes: dstSlice, count: len * 2), Float(peak) / 32_768)
            }

        case .convert:
            let capacity = AVAudioFrameCount(ceil(Double(count) * target.sampleRate / source.sampleRate)) + 64
            if (input?.frameCapacity ?? 0) < count {
                input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count)
            }
            if (output?.frameCapacity ?? 0) < capacity {
                output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
            }
            guard let converter, let input, let output else { throw Failure.format }
            input.frameLength = count
            output.frameLength = 0
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList
            ) == noErr else { throw Failure.copy }
            var consumed = false
            var error: NSError?
            let result = converter.convert(to: output, error: &error) { _, state in
                if consumed {
                    state.pointee = .noDataNow
                    return nil
                }
                consumed = true
                state.pointee = .haveData
                return input
            }
            guard result != .error else { throw Failure.conversion }
            guard let pcm = output.int16ChannelData?[0] else { throw Failure.conversion }
            emit(pcm, frames: Int(output.frameLength), send: send)
        }
    }

    private func emit(_ pcm: UnsafePointer<Int16>, frames: Int, send: (Data, Float) -> Void) {
        for offset in stride(from: 0, to: frames, by: 960) {
            let len = min(960, frames - offset)
            let ptr = pcm + offset
            var peak: Int32 = 0
            for i in 0..<len {
                let s = Int32(Int16(littleEndian: ptr[i]))
                let mag = s < 0 ? -s : s
                if mag > peak { peak = mag }
            }
            send(Data(bytes: ptr, count: len * 2), Float(peak) / 32_768)
        }
    }
}
