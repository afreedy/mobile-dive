import AVFAudio
import CoreGraphics
import Foundation
import UIKit

/// Keep system messages, userInfo and media out of diagnostics.
enum CaptureStep: String {
    case category = "audio-category", activate = "audio-activate"
    case microphone = "capture-mic", screen = "capture-screen", stream = "capture-start"

    func message(_ code: Int) -> String {
        let text: String
        switch self {
        case .category: text = "iOS couldn’t configure call audio."
        case .activate: text = "iOS couldn’t activate call audio."
        case .microphone: text = "iOS couldn’t attach the shared microphone."
        case .screen: text = "iOS couldn’t attach the shared display."
        case .stream: text = "iOS couldn’t start the sharing stream."
        }
        return "\(text) (\(code)) Try again."
    }
}

#if !targetEnvironment(simulator)
import Accelerate
import CoreImage
import ImageIO
@preconcurrency import ScreenCaptureKit

/// One session, one pair of serial callback queues. Screens and audio never
/// touch storage. Keep the last frame on a still screen, but invalidate it on
/// interrupted capture so a stopped session can't supply a fresh-looking view.
private final class PhoneMedia: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let videoQueue = DispatchQueue(label: "dive.display", qos: .userInitiated)
    let audioQueue = DispatchQueue(label: "dive.voice", qos: .userInteractive)
    private final class Frame {
        var pixels: CVPixelBuffer?
        let shape: Shape
        var rendered: CGImage?
        var pose: ScreenPose?
        init(pixels: CVPixelBuffer, shape: Shape) {
            self.pixels = pixels
            self.shape = shape
        }
    }

    private let audio = CaptureAudio()
    private let fail: (String?, String?) -> Void
    private let lock = NSLock()
    private let renderLock = NSLock()
    private var sink: ((Data) -> Void)?
    private var current: Frame?
    private var videoAt = 0.0
    private var audioAt = 0.0
    private var peak: Float = 0
    private var changed: (@Sendable () -> Void)?
    private var firstTracks: AsyncStream<Void>.Continuation?
    private var shown: ScreenPose?
    /// Sizes and turns of the newest frame on a phone that folds.
    private var detail: String?
    var note: String? { lock.withLock { detail } }

    /// How iOS described a frame's shape. Only a phone with two screens needs it.
    private struct Shape {
        var marked = 0
        var content = [CGRect]()
    }
    // Only accessed on videoQueue. A trailing notify preserves the last
    // visual change in a burst even if the display goes completely idle.
    /// The newest frame, kept on a phone that folds. The fold may be noticed
    /// after it arrived, and a still screen sends no other.
    private var newest: (CVPixelBuffer, Shape)?
    private var notifyScheduled = false
    private var nextNotify = 0.0
    private var minNotifyGap = 1.0 / 15.0
    private var lastAccepted = 0.0
    private var frameWaiters = [(id: UInt64, after: Double, cont: CheckedContinuation<Bool, Never>)]()
    private var nextWaiterID: UInt64 = 1
    // Reusable planar scratch buffers for YUV downscale-before-convert (confined to renderLock).
    private var yScratch = Data()
    private var cbCrScratch = Data()
    /// Only instantiated for foldable devices that require arbitrary crop/rotation.
    private lazy var renderer = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bgraBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    private static let argbBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
    private static let yuvToArgbVideoInfo: vImage_YpCbCrToARGB = {
        var info = vImage_YpCbCrToARGB()
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        vImageConvert_YpCbCrToARGB_GenerateConversion(kvImage_YpCbCrToARGBMatrix_ITU_R_709_2, &range, &info, kvImage420Yp8_CbCr8, kvImageARGB8888, vImage_Flags(kvImageNoFlags))
        return info
    }()
    private static let yuvToArgbFullInfo: vImage_YpCbCrToARGB = {
        var info = vImage_YpCbCrToARGB()
        var range = vImage_YpCbCrPixelRange(Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255, YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0)
        vImageConvert_YpCbCrToARGB_GenerateConversion(kvImage_YpCbCrToARGBMatrix_ITU_R_709_2, &range, &info, kvImage420Yp8_CbCr8, kvImageARGB8888, vImage_Flags(kvImageNoFlags))
        return info
    }()

    func setMinNotifyGap(_ gap: Double) {
        lock.withLock { minNotifyGap = max(1.0 / 30.0, gap) }
    }

    /// Event-driven wait for a screen frame strictly newer than `timestamp`.
    func waitForFrame(after timestamp: Double, timeout: Double) async -> Bool {
        if lock.withLock({ sink == nil }) { return false }
        if lock.withLock({ videoAt > timestamp }) { return true }
        guard timeout > 0 else { return false }
        return await withCheckedContinuation { cont in
            let registered: (result: Bool?, id: UInt64) = lock.withLock {
                guard sink != nil else { return (false, 0) }
                if videoAt > timestamp { return (true, 0) }
                let id = nextWaiterID
                nextWaiterID &+= 1
                frameWaiters.append((id, timestamp, cont))
                return (nil, id)
            }
            if let result = registered.result { cont.resume(returning: result); return }
            let waiterID = registered.id
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self else { return }
                let expired: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                    guard let idx = self.frameWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return self.frameWaiters.remove(at: idx).cont
                }
                if let expired {
                    let ok = self.lock.withLock { self.sink != nil && self.videoAt > timestamp }
                    expired.resume(returning: ok)
                }
            }
        }
    }

    private func wakeFrameWaiters(at timestamp: Double, live: Bool) {
        let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
            guard !frameWaiters.isEmpty else { return [] }
            if !live {
                let all = frameWaiters.map { $0.cont }
                frameWaiters.removeAll(keepingCapacity: true)
                return all
            }
            var woke = [CheckedContinuation<Bool, Never>]()
            var kept = [(id: UInt64, after: Double, cont: CheckedContinuation<Bool, Never>)]()
            for entry in frameWaiters {
                if timestamp > entry.after { woke.append(entry.cont) } else { kept.append(entry) }
            }
            frameWaiters = kept
            return woke
        }
        for waiter in ready { waiter.resume(returning: live) }
    }

    /// Zero-CIContext Accelerate/vImage conversion from BGRA or 420v/420f YCbCr CVPixelBuffer
    /// to CGImage. Works reliably in the background without GPU access and is 5-15x faster than software CIContext.
    private func renderFast(_ pixels: CVPixelBuffer) -> CGImage? {
        let formatType = CVPixelBufferGetPixelFormatType(pixels)
        let isBGRA = formatType == kCVPixelFormatType_32BGRA
        let is420v = formatType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let is420f = formatType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard isBGRA || is420v || is420f,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }

        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        guard width > 0, height > 0 else { return nil }
        let ratio = min(1.0, 1536.0 / Double(height))
        let dstW = ratio < 1.0 ? max(2, Int((Double(width) * ratio).rounded())) : width
        let dstH = ratio < 1.0 ? max(2, Int((Double(height) * ratio).rounded())) : height
        let dstRowBytes = dstW * 4
        let byteCount = dstRowBytes * dstH

        if isBGRA {
            guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
            let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
            guard rowBytes >= width * 4 else { return nil }

            if dstW == width && dstH == height {
                var copied = Data(count: byteCount)
                copied.withUnsafeMutableBytes { outRaw in
                    guard let dst = outRaw.baseAddress else { return }
                    if rowBytes == dstRowBytes {
                        memcpy(dst, base, byteCount)
                    } else {
                        for row in 0..<height {
                            memcpy(dst + row * dstRowBytes, base + row * rowBytes, dstRowBytes)
                        }
                    }
                }
                guard let provider = CGDataProvider(data: copied as CFData) else { return nil }
                return CGImage(
                    width: dstW, height: dstH,
                    bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: dstRowBytes,
                    space: space, bitmapInfo: Self.bgraBitmapInfo,
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
                )
            }

            var src = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
            var scaledData = Data(count: byteCount)
            let err: vImage_Error = scaledData.withUnsafeMutableBytes { outRaw in
                guard let dstPtr = outRaw.baseAddress else { return kvImageMemoryAllocationError }
                var dst = vImage_Buffer(data: dstPtr, height: vImagePixelCount(dstH), width: vImagePixelCount(dstW), rowBytes: dstRowBytes)
                return vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            }
            guard err == kvImageNoError, let provider = CGDataProvider(data: scaledData as CFData) else { return nil }
            return CGImage(
                width: dstW, height: dstH,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: dstRowBytes,
                space: space, bitmapInfo: Self.bgraBitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )
        }

        // Biplanar YCbCr 4:2:0 (420v / 420f) -> ARGB8888 via NEON-accelerated vImage.
        // Scale planar Y (1 B/px) and CbCr (0.5 B/px) BEFORE YUV->ARGB conversion to avoid
        // a 15 MB full-resolution ARGB allocation and convert 3.5x fewer pixels.
        guard CVPixelBufferGetPlaneCount(pixels) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let cbCrBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return nil }
        let srcYWidth = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let srcYHeight = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let srcCbCrWidth = CVPixelBufferGetWidthOfPlane(pixels, 1)
        let srcCbCrHeight = CVPixelBufferGetHeightOfPlane(pixels, 1)
        var srcYp = vImage_Buffer(
            data: yBase,
            height: vImagePixelCount(srcYHeight),
            width: vImagePixelCount(srcYWidth),
            rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        )
        var srcCbCr = vImage_Buffer(
            data: cbCrBase,
            height: vImagePixelCount(srcCbCrHeight),
            width: vImagePixelCount(srcCbCrWidth),
            rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        )
        var convInfo = is420f ? Self.yuvToArgbFullInfo : Self.yuvToArgbVideoInfo
        let evenDstW = dstW & ~1
        let evenDstH = dstH & ~1
        let outW = evenDstW >= 2 ? evenDstW : dstW
        let outH = evenDstH >= 2 ? evenDstH : dstH
        let outRowBytes = outW * 4
        var finalData = Data(count: outRowBytes * outH)

        if outW == width && outH == height {
            let convErr: vImage_Error = finalData.withUnsafeMutableBytes { outRaw in
                guard let dstPtr = outRaw.baseAddress else { return kvImageMemoryAllocationError }
                var dst = vImage_Buffer(data: dstPtr, height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: outRowBytes)
                return vImageConvert_420Yp8_CbCr8ToARGB8888(&srcYp, &srcCbCr, &dst, &convInfo, nil, 255, vImage_Flags(kvImageNoFlags))
            }
            guard convErr == kvImageNoError else { return nil }
        } else {
            let cW = max(1, outW / 2)
            let cH = max(1, outH / 2)
            let yNeed = outW * outH
            let cNeed = cW * 2 * cH
            if yScratch.count < yNeed { yScratch = Data(count: yNeed) }
            if cbCrScratch.count < cNeed { cbCrScratch = Data(count: cNeed) }
            let pipeErr: vImage_Error = yScratch.withUnsafeMutableBytes { yRaw in
                cbCrScratch.withUnsafeMutableBytes { cRaw in
                    finalData.withUnsafeMutableBytes { outRaw in
                        guard let yPtr = yRaw.baseAddress, let cPtr = cRaw.baseAddress, let dstPtr = outRaw.baseAddress else {
                            return kvImageMemoryAllocationError
                        }
                        var scaledY = vImage_Buffer(data: yPtr, height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: outW)
                        let yErr = vImageScale_Planar8(&srcYp, &scaledY, nil, vImage_Flags(kvImageNoFlags))
                        guard yErr == kvImageNoError else { return yErr }
                        var scaledC = vImage_Buffer(data: cPtr, height: vImagePixelCount(cH), width: vImagePixelCount(cW), rowBytes: cW * 2)
                        let cErr = vImageScale_CbCr8(&srcCbCr, &scaledC, nil, vImage_Flags(kvImageNoFlags))
                        guard cErr == kvImageNoError else { return cErr }
                        var dst = vImage_Buffer(data: dstPtr, height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: outRowBytes)
                        return vImageConvert_420Yp8_CbCr8ToARGB8888(&scaledY, &scaledC, &dst, &convInfo, nil, 255, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
            guard pipeErr == kvImageNoError else { return nil }
        }
        guard let provider = CGDataProvider(data: finalData as CFData) else { return nil }
        return CGImage(
            width: outW, height: outH,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outRowBytes,
            space: space, bitmapInfo: Self.argbBitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    init(pose: ScreenPose?, pcm: @escaping (Data) -> Void, fail: @escaping (String?, String?) -> Void) {
        shown = pose
        sink = pcm
        self.fail = fail
        super.init()
    }
    var pose: ScreenPose? { lock.withLock { shown } }
    /// The phone was folded, opened or turned. Read the newest frame again.
    func follow(_ pose: ScreenPose) {
        lock.withLock { shown = pose }
        videoQueue.async { [self] in
            guard let (pixels, shape) = newest else { return }
            let t = now
            let frame = Frame(pixels: pixels, shape: shape)
            let change = lock.withLock { () -> (@Sendable () -> Void)? in
                guard sink != nil else { return nil }
                current = frame
                videoAt = t
                if audioAt > 0 { firstTracks?.yield(()) }
                return changed
            }
            nextNotify = t + 1.0 / 15
            change?()
        }
    }

    var hasFrame: Bool { lock.withLock { current != nil } }
    var latestFrame: CGImage? {
        let fast: (done: Bool, image: CGImage?) = lock.withLock {
            guard sink != nil, let frame = current else { return (true, nil) }
            if let image = frame.rendered, frame.pose == shown { return (true, image) }
            return (false, nil)
        }
        if fast.done { return fast.image }
        return renderLock.withLock {
            let work: (frame: Frame, pixels: CVPixelBuffer, pose: ScreenPose?)? = lock.withLock {
                guard sink != nil, let frame = current else { return nil }
                if frame.rendered != nil && frame.pose == shown { return nil }
                guard let pixels = frame.pixels else { return nil }
                return (frame, pixels, shown)
            }
            guard let (frame, pixels, activePose) = work else {
                return lock.withLock {
                    guard sink != nil, let frame = current, frame.pose == shown else { return nil }
                    return frame.rendered
                }
            }
            // Prefer Accelerate/vImage directly on BGRA buffers (background-safe,
            // zero GPU, ~10x faster than software CIContext). Foldables fall back
            // to CoreImage for dynamic black-bar cropping and rotation.
            let output: CGImage
            if activePose?.folds != true, let fastImage = renderFast(pixels) {
                output = fastImage
            } else {
                let image = CIImage(cvPixelBuffer: pixels)
                let scaled: CIImage
                if let activePose, activePose.folds {
                    scaled = screen(image, frame.shape, pose: activePose)
                } else {
                    let ratio = min(1, 1536 / image.extent.height)
                    scaled = ratio < 1 ? image.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio)) : image
                }
                guard let rendered = renderer.createCGImage(scaled, from: scaled.extent.integral,
                                                            format: .RGBA8, colorSpace: space) else {
                    finish("Couldn’t read the screen. Stop sharing and try again.")
                    return nil
                }
                output = rendered
            }
            return lock.withLock {
                guard sink != nil, current != nil else { return nil }
                if current === frame && shown == activePose {
                    frame.rendered = output
                    frame.pose = activePose
                    if activePose?.folds != true { frame.pixels = nil }
                }
                return output
            }
        }
    }
    var lastFrameAt: Double { lock.withLock { videoAt } }
    var lastAudioAt: Double { lock.withLock { audioAt } }
    var level: Float { lock.withLock { peak } }
    private var live: Bool { lock.withLock { sink != nil } }
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Called on the capture queue after each new frame.
    func watch(_ change: @escaping @Sendable () -> Void) { lock.withLock { changed = change } }

    /// Either track can arrive before startCapture returns. Subscribe and
    /// test under the same lock, including when a frame was just invalidated.
    func waitForTracks() async throws -> Bool {
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer {
            lock.withLock { firstTracks = nil }
            signal.finish()
        }
        let started = lock.withLock {
            guard sink != nil else { return false }
            firstTracks = signal
            if current != nil && audioAt > 0 { signal.yield(()) }
            return true
        }
        guard started else { return false }
        for await _ in events {
            try Task.checkCancellation()
            if lock.withLock({ current != nil && audioAt > 0 }) { return true }
        }
        try Task.checkCancellation()
        // On stream failure, let the callback end capture with its diagnostic.
        return false
    }

    @discardableResult func invalidate() -> Bool {
        let (did, waiters): (Bool, [CheckedContinuation<Bool, Never>]) = lock.withLock {
            guard sink != nil else { return (false, []) }
            sink = nil
            changed = nil
            firstTracks?.finish()
            firstTracks = nil
            current = nil
            videoAt = 0
            audioAt = 0
            peak = 0
            let pending = frameWaiters.map { $0.cont }
            frameWaiters.removeAll()
            return (true, pending)
        }
        for waiter in waiters { waiter.resume(returning: false) }
        return did
    }
    private func finish(_ reason: String?, diagnostic: String? = nil) {
        if invalidate() { fail(reason, diagnostic) }
    }
    // The owner's report may be shared. Keep only a fixed category and code.
    private static func streamDiagnostic(_ error: NSError, domain: String, userStopped: Int) -> String? {
        let screen = error.domain == domain
        if screen && error.code == userStopped { return nil }
        return (screen ? "SCStream " : "other stream error ") + String(error.code)
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let diagnostic = Self.streamDiagnostic(error as NSError, domain: SCStreamErrorDomain,
                                               userStopped: SCStreamError.userStopped.rawValue)
        finish(diagnostic == nil ? nil : "Screen sharing ended. Start again when you're ready.",
               diagnostic: diagnostic)
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard live, sample.isValid else { return }
        switch type {
        case .microphone:
            guard sample.dataReadiness == .ready else { return }
            do {
                try audio.process(sample) { data, volume in
                    let destination = lock.withLock { () -> ((Data) -> Void)? in
                        guard let sink else { return nil }
                        audioAt = now
                        if current != nil { firstTracks?.yield(()) }
                        peak = max(volume, peak * 0.86)
                        return sink
                    }
                    destination?(data)
                }
            } catch {
                finish("The microphone format changed. Check the input and try again.")
            }
        case .screen:
            receiveFrame(sample)
        default:
            break
        }
    }

    private func receiveFrame(_ sample: CMSampleBuffer) {
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]])?.first
        if let value = info?[.status] as? NSNumber, let status = SCFrameStatus(rawValue: value.intValue) {
            switch status {
            case .idle: return
            case .stopped: finish(nil); return
            case .blank, .suspended:
                newest = nil
                lock.withLock { current = nil; videoAt = 0 }
                return
            default: break
            }
        }
        guard sample.dataReadiness == .ready, let pixels = sample.imageBuffer else { return }
        let orientation = (info?[.videoOrientation] as? NSNumber)?.uint32Value
        var shape = Shape()
        if pose?.folds == true {
            shape = Self.shape(info, orientation: orientation)
            newest = (pixels, shape)
        } else {
            guard CVPixelBufferGetHeight(pixels) > CVPixelBufferGetWidth(pixels),
                  orientation == nil || orientation == CGImagePropertyOrientation.up.rawValue else {
                finish("Turn your iPhone upright, then start again.")
                return
            }
        }
        let t = now
        let (gap, hasWaiters): (Double, Bool) = lock.withLock { (minNotifyGap, !frameWaiters.isEmpty) }
        // Dynamic frame-rate pacing: drop excess intermediate frames immediately when
        // idle or thermally constrained, while always retaining the latest frame and
        // scheduling a trailing notify so the resting frame of an animation is never lost.
        let frame = Frame(pixels: pixels, shape: shape)
        let change = lock.withLock { () -> (@Sendable () -> Void)? in
            guard sink != nil else { return nil }
            current = frame
            videoAt = t
            if audioAt > 0 { firstTracks?.yield(()) }
            return changed
        }
        if hasWaiters { wakeFrameWaiters(at: t, live: true) }
        guard let change else { return }
        if t >= nextNotify {
            lastAccepted = t
            nextNotify = t + gap
            change()
        } else if !notifyScheduled {
            notifyScheduled = true
            let delay = max(0.005, nextNotify - t)
            videoQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.notifyScheduled = false
                let (trailing, nextGap): ((@Sendable () -> Void)?, Double) = self.lock.withLock {
                    guard self.sink != nil, self.current != nil else { return (nil, self.minNotifyGap) }
                    return (self.changed, self.minNotifyGap)
                }
                self.lastAccepted = self.now
                self.nextNotify = self.lastAccepted + nextGap
                trailing?()
            }
        }
    }

    /// The attached part in use is in points of the frame. Try it with and
    /// without the frame's scale. The screen's own shape decides.
    private static func shape(_ info: [SCStreamFrameInfo: Any]?, orientation: UInt32?) -> Shape {
        var shape = Shape()
        switch orientation.flatMap(CGImagePropertyOrientation.init) {
        case .right: shape.marked = 1
        case .down: shape.marked = 2
        case .left: shape.marked = 3
        default: break
        }
        if let value = info?[.contentRect] {
            let rect = (value as? NSValue)?.cgRectValue ??
                (CFGetTypeID(value as CFTypeRef) == CFDictionaryGetTypeID() ? CGRect(dictionaryRepresentation: value as! CFDictionary) : nil)
            if let rect, rect.width > 0, rect.height > 0 {
                let scale = (info?[.scaleFactor] as? NSNumber)?.doubleValue ?? 1
                shape.content = [rect.applying(CGAffineTransform(scaleX: scale, y: scale)), rect]
            }
        }
        return shape
    }

    /// The lit screen, upright, from whatever part of the frame shows it.
    private func screen(_ image: CIImage, _ shape: Shape, pose: ScreenPose) -> CIImage {
        let size = image.extent.size
        func place(_ part: CGRect) -> CGRect {
            CGRect(x: part.minX, y: size.height - part.maxY, width: part.width, height: part.height)
        }
        let plan = ScreenFit.plan(size, marked: shape.marked, content: shape.content, pose: pose) { part in
            var bytes = [UInt8](repeating: 255, count: 32 * 32 * 4)
            let cut = image.cropped(to: place(part))
            let small = cut.transformed(by: CGAffineTransform(translationX: -cut.extent.minX, y: -cut.extent.minY)
                .concatenating(CGAffineTransform(scaleX: 32 / cut.extent.width, y: 32 / cut.extent.height)))
            renderer.render(small, toBitmap: &bytes, rowBytes: 128, bounds: CGRect(x: 0, y: 0, width: 32, height: 32),
                            format: .RGBA8, colorSpace: space)
            return bytes.enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element < 12 }
        }
        described(ScreenFit.note(size, marked: shape.marked, content: shape.content, plan: plan))
        let turns: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        let part = image.cropped(to: place(plan.crop).integral).oriented(turns[plan.turn & 3])
        let target = pose.size(within: 1536)
        return part.transformed(by: CGAffineTransform(translationX: -part.extent.minX, y: -part.extent.minY)
            .concatenating(CGAffineTransform(scaleX: target.width / part.extent.width, y: target.height / part.extent.height)))
            .cropped(to: CGRect(origin: .zero, size: target))
    }

    private func described(_ text: String) { lock.withLock { detail = text } }
}

/// One instance per deliberate press of Start. Stopping never reopens the
/// picker or switches to the hardware mic outside the system sharing session.
@MainActor final class PhoneCapture: NSObject, SCContentSharingPickerObserver {
    var onApproval: (() throws -> Void)?
    private(set) var failure: (CaptureStep, Int)?
    private(set) var systemSpeech = false
    private var approved: SCContentFilter?
    private let selection = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var onPicker: (() -> Void)?
    var onReady: (() -> Void)?
    var onEnd: ((String?) -> Void)?
    var hasFrame: Bool { media?.hasFrame ?? false }
    var latestFrame: CGImage? { media?.latestFrame }
    var lastFrameAt: TimeInterval { media?.lastFrameAt ?? 0 }
    var lastAudioAt: TimeInterval { media?.lastAudioAt ?? 0 }
    var level: Float { media?.level ?? 0 }
    func watch(_ change: @escaping @Sendable () -> Void) { media?.watch(change) }
    func waitForFrame(after timestamp: TimeInterval, timeout: TimeInterval) async -> Bool {
        await media?.waitForFrame(after: timestamp, timeout: timeout) ?? false
    }
    var size: CGSize {
        guard let image = latestFrame else { return .zero }
        return CGSize(width: image.width, height: image.height)
    }

    private enum Stage { case idle, permission, picker, approved, starting, live, ended }
    private var stage: Stage = .idle
    private let pcm: (Data) -> Void
    private let picker = SCContentSharingPicker.shared
    private var observing = false
    private var media: PhoneMedia?
    private var capture: SCStream?
    private var streamConfig: SCStreamConfiguration?
    private var captureActive = true
    private var appliedInterval = 0.0
    private var idleRelaxTask: Task<Void, Never>?
    private var thermalToken: UUID?
    private var notices = [NSObjectProtocol]()
    private var watchdog: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private static weak var audioOwner: PhoneCapture?

    /// Dynamically adjusts ScreenCaptureKit `minimumFrameInterval` between
    /// active execution/settle rates and low-power idle listening rates,
    /// respecting the current `ThermalEnvelope`.
    func setCaptureActive(_ active: Bool) {
        if active {
            idleRelaxTask?.cancel()
            idleRelaxTask = nil
            captureActive = true
            applyPacing()
        } else {
            guard captureActive || idleRelaxTask == nil else { return }
            idleRelaxTask?.cancel()
            idleRelaxTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard let self, !Task.isCancelled, self.stage == .live else { return }
                self.captureActive = false
                self.applyPacing()
            }
        }
    }

    private func applyPacing() {
        guard stage == .starting || stage == .live else { return }
        let policy = ThermalEnvelope.shared.policy
        let target = captureActive ? policy.activeFrameInterval : policy.idleFrameInterval
        guard abs(target - appliedInterval) > 0.004 else { return }
        appliedInterval = target
        media?.setMinNotifyGap(target)
        #if os(macOS) || targetEnvironment(macCatalyst)
        if let stream = capture, let config = streamConfig {
            config.minimumFrameInterval = CMTime(seconds: target, preferredTimescale: 600)
            Task { try? await stream.updateConfiguration(config) }
        }
        #endif
    }

    /// Set for a phone with two screens. Others stay as they are.
    private(set) var pose: ScreenPose?
    init(pose: ScreenPose? = nil, pcm: @escaping (Data) -> Void) {
        self.pose = pose
        self.pcm = pcm
        super.init()
    }
    func follow(_ pose: ScreenPose) {
        self.pose = pose
        media?.follow(pose)
    }
    /// What iOS shares on this phone, for the report. Numbers only.
    private var content: String?
    private var lastFrame: String?
    private var streamError: String?
    var note: String? {
        guard let content else { return streamError }
        let picture = content + ((media?.note ?? lastFrame).map { " · frame " + $0 } ?? "")
        return picture + (streamError.map { " · " + $0 } ?? "")
    }

    /// A control press can activate output before the system picker takes
    /// focus. This category cannot record. Only the approved SCStream below
    /// may provide microphone samples.
    func prepareControlPlayback(_ startPlayer: () -> Bool) -> Bool {
        let app = UIApplication.shared
        guard stage == .idle, onApproval != nil, Self.audioOwner == nil,
              !Task.isCancelled, app.applicationState == .background,
              app.isProtectedDataAvailable else { return false }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch { return false }
        guard startPlayer() else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
        Self.audioOwner = self
        return true
    }

    func present() {
        guard stage == .idle else { return }
        stage = .permission
        let fromControl = onApproval != nil
        Task { @MainActor [weak self] in
            let granted: Bool
            if fromControl {
                // Never prompt for first-use microphone access from the background.
                granted = AVAudioApplication.shared.recordPermission == .granted
            } else {
                granted = await AVAudioApplication.requestRecordPermission()
            }
            guard let self, stage == .permission else { return }
            guard granted else {
                let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Kestrel"
                end("Allow Microphone in Settings → Apps → \(name).")
                return
            }
            let app = UIApplication.shared
            guard app.isProtectedDataAvailable,
                  (app.applicationState == .background) == fromControl else {
                end("Return to the app to start sharing.")
                return
            }
            guard picker.isAvailable else { end("End any other screen sharing session and try again."); return }
            stage = .picker
            picker.add(self)
            observing = true
            var settings = SCContentSharingPickerConfiguration()
            settings.showsMicrophoneControl = true
            picker.defaultConfiguration = settings
            picker.isActive = true
            picker.present(using: .display)
            onPicker?()
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in
            if self?.stage == .picker || self?.stage == .approved { self?.end(nil) }
        }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in self?.end("Couldn’t open screen sharing. Please try again.") }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        Task { @MainActor [weak self] in
            guard let self, observing, stage != .ended else { return }
            guard filter.style == .display else { end("Choose Share Entire Screen to control other apps."); return }
            guard filter.isMicrophoneEnabled else { end("In the sharing panel, turn on Microphone first. Then choose Share Entire Screen."); return }
            guard stage == .picker else { return }
            guard UIApplication.shared.isProtectedDataAvailable else { end(nil); return }
            if onApproval != nil {
                // Hand the selection back to the task performing the intent.
                approved = filter
                stage = .approved
                selection.continuation.yield(())
                return
            }
            stage = .starting
            await start(filter)
        }
    }

    func startApprovedCapture() async {
        for await _ in selection.stream { break }
        guard stage == .approved, let filter = approved, let onApproval else { return }
        approved = nil
        let app = UIApplication.shared
        guard !Task.isCancelled, app.applicationState == .background, app.isProtectedDataAvailable,
              filter.style == .display, filter.isMicrophoneEnabled else { end(nil); return }
        do { try onApproval() }
        catch {
            end("Allow Live Activities for Kestrel to start a call from Control Center.")
            return
        }
        stage = .starting
        await start(filter)
    }

    /// Without HFP, which would put headphones into phone call sound for every app.
    private static let loud: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
    /// Where the sound goes, and whether it had to be moved. For the report.
    var onOutput: ((String) -> Void)?
    private var moves = 0

    /// Sharing the microphone moves all sound to the earpiece, as in a phone
    /// call. Only a session that may record can ask for the speaker instead.
    /// Headphones and other outputs stay as they are.
    private func leaveEarpiece(_ moment: String) {
        guard stage == .starting || stage == .live, !systemSpeech, Self.audioOwner === self else { return }
        let session = AVAudioSession.sharedInstance()
        func output() -> String { session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+") }
        let before = output()
        guard session.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) else {
            onOutput?("\(moment): \(before)")
            return
        }
        // Two sides that both insist would go on for ever.
        guard moves < 8 else { return }
        moves += 1
        var refused = ""
        do {
            if session.category != .playAndRecord { try session.setCategory(.playAndRecord, mode: .default, options: Self.loud) }
            try session.setActive(true)
            try session.overrideOutputAudioPort(.speaker)
        } catch {
            refused = " (\((error as NSError).code))"
            if session.category != .playAndRecord { try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers]) }
        }
        onOutput?("\(moment): \(before) to \(output())\(refused)")
    }

    private func configureAudio(_ step: inout CaptureStep) throws {
        guard Self.audioOwner !== self else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: Self.loud)
        step = .activate
        do {
            try session.setActive(true)
            Self.audioOwner = self
        } catch let error as NSError where onApproval != nil &&
                error.domain == NSOSStatusErrorDomain &&
                error.code == Int(AVAudioSession.ErrorCode.cannotStartPlaying.rawValue) {
            systemSpeech = true
        }
    }

    private func start(_ filter: SCContentFilter) async {
        var step = CaptureStep.category
        do {
            try configureAudio(&step)
            if onApproval != nil {
                let app = UIApplication.shared
                guard !Task.isCancelled, stage == .starting, app.applicationState == .background,
                      app.isProtectedDataAvailable, filter.isMicrophoneEnabled else { end(nil); return }
            }
            observeInterruptions()
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            config.captureDynamicRange = .SDR
            let initialInterval = ThermalEnvelope.shared.policy.activeFrameInterval
            #if os(macOS) || targetEnvironment(macCatalyst)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.queueDepth = 2
            config.minimumFrameInterval = CMTime(seconds: initialInterval, preferredTimescale: 600)
            #endif
            appliedInterval = initialInterval
            captureActive = true
            let points = filter.contentRect.size
            if pose?.folds == true || points.width >= points.height {
                content = "\(Int(points.width.rounded()))x\(Int(points.height.rounded())) at \(filter.pointPixelScale)x"
            }
            if pose?.folds == true {
                // Which screen this describes isn't certain, and the other one
                // may light up later. Take whole frames and find it in them.
            } else if points.width > 0, points.height > 0 {
                guard points.height > points.width else { end("Turn your iPhone upright and try again."); return }
                let scale = min(max(1, CGFloat(filter.pointPixelScale)), 1536 / points.height)
                config.width = max(2, Int((points.width * scale / 2).rounded()) * 2)
                config.height = max(2, Int((points.height * scale / 2).rounded()) * 2)
            }
            let output = PhoneMedia(pose: pose, pcm: pcm) { [weak self] message, diagnostic in
                Task { @MainActor in
                    guard let self, self.stage != .ended else { return }
                    self.streamError = diagnostic
                    self.end(message)
                }
            }
            output.setMinNotifyGap(initialInterval)
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            media = output
            capture = stream
            streamConfig = config
            thermalToken = ThermalEnvelope.shared.observe { [weak self] _ in
                Task { @MainActor in self?.applyPacing() }
            }
            step = .microphone
            try stream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: output.audioQueue)
            step = .screen
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.videoQueue)
            let start = ProcessInfo.processInfo.systemUptime
            watchdog = Task { @MainActor [weak self] in
                var unavailableSince: TimeInterval?
                var microphone = MicWatch()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard let self, !Task.isCancelled, stage != .ended else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if stage == .live && !stream.isCapturing { end(nil); return }
                    // During an app switch iOS may suspend the display briefly.
                    // The sink drops its old frame immediately. Allow recovery
                    // without relying on new frames while the display is idle.
                    if stage == .live && !hasFrame {
                        if unavailableSince == nil { unavailableSince = now }
                    } else {
                        unavailableSince = nil
                    }
                    // Folding switches one screen off and the other on.
                    let gap: TimeInterval = pose?.folds == true ? 6 : 2
                    if (stage == .starting && now - start > 12) || now - (unavailableSince ?? now) > gap {
                        end("Screen sharing paused. Return to the app and try again.")
                        return
                    }
                    if stage == .live {
                        switch microphone.step(at: now, lastAudio: lastAudioAt) {
                        case .fine: break
                        case .reclaim: if !systemSpeech { Self.reclaim() }
                        case .lost:
                            end("Another app kept the microphone, so the call ended. Start again when it’s free.")
                            return
                        }
                    } else if now - max(start, lastAudioAt) > 6 {
                        end("No microphone audio. Close other screen viewers and try again.")
                        return
                    }
                }
            }
            step = .stream
            try await stream.startCapture()
            guard stage == .starting else { try? await stream.stopCapture(); return }
            while stage == .starting {
                guard try await output.waitForTracks() else { return }
                try Task.checkCancellation()
                guard stage == .starting, UIApplication.shared.isProtectedDataAvailable else { end(nil); return }
                guard latestFrame != nil, lastAudioAt > 0 else { continue }
                // Before the voice gets its player, which a new output may stop.
                leaveEarpiece("start")
                stage = .live
                onReady?()
                return
            }
        } catch is CancellationError {
            end(nil)
        } catch {
            guard stage != .ended else { return }
            let code = (error as NSError).code
            failure = (step, code)
            end(step.message(code))
        }
    }

    /// Off the main thread, because iOS may take a moment to answer.
    private static func reclaim() {
        Task.detached(priority: .userInitiated) { try? AVAudioSession.sharedInstance().setActive(true) }
    }

    private func observeInterruptions() {
        let center = NotificationCenter.default
        notices.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.stage == .live { self?.leaveEarpiece("change") } }
        })
        notices.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification,
                                           object: nil, queue: .main) { [weak self] _ in
            // The watchdog keeps trying. A phone call can last, so it gives up.
            Task { @MainActor in
                if let self, Self.audioOwner === self, self.stage != .ended { Self.reclaim() }
            }
        })
        notices.append(center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.end("Your iPhone locked, so the call ended. Start again when you’re ready.") }
        })
    }

    private func end(_ reason: String?) {
        guard stage != .ended else { return }
        let notify = onEnd
        terminate()
        notify?(reason)
    }

    private func terminate() {
        guard stage != .ended else { return }
        stage = .ended
        selection.continuation.finish()
        approved = nil
        onPicker = nil
        onApproval = nil
        onEnd = nil
        onReady = nil
        onOutput = nil
        lastFrame = media?.note
        media?.invalidate()
        media = nil
        idleRelaxTask?.cancel()
        idleRelaxTask = nil
        if let token = thermalToken {
            ThermalEnvelope.shared.removeObserver(token)
            thermalToken = nil
        }
        streamConfig = nil
        watchdog?.cancel()
        watchdog = nil
        for notice in notices { NotificationCenter.default.removeObserver(notice) }
        notices.removeAll()
        if observing {
            observing = false
            picker.remove(self)
            picker.isActive = false
        }
        let stream = capture
        capture = nil
        cleanup = Task { @MainActor [self] in
            if let stream { try? await stream.stopCapture() }
            if Self.audioOwner === self {
                Self.audioOwner = nil
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    func stop() async {
        terminate()
        await cleanup?.value
    }
}
#else
@MainActor final class PhoneCapture: NSObject {
    var onPicker: (() -> Void)?
    var onApproval: (() throws -> Void)?
    let failure: (CaptureStep, Int)? = nil
    let systemSpeech = false
    var onOutput: ((String) -> Void)?
    func prepareControlPlayback(_ startPlayer: () -> Bool) -> Bool { false }
    func startApprovedCapture() async {}
    var onReady: (() -> Void)?
    var onEnd: ((String?) -> Void)?
    let hasFrame = false
    let latestFrame: CGImage? = nil
    let lastFrameAt: TimeInterval = 0
    let lastAudioAt: TimeInterval = 0
    let level: Float = 0
    let size: CGSize = .zero
    let pose: ScreenPose? = nil
    let note: String? = nil
    init(pose: ScreenPose? = nil, pcm: @escaping (Data) -> Void) { super.init() }
    func follow(_ pose: ScreenPose) {}
    func watch(_ change: @escaping @Sendable () -> Void) {}
    func waitForFrame(after timestamp: TimeInterval, timeout: TimeInterval) async -> Bool { false }
    func setCaptureActive(_ active: Bool) {}
    func present() { onEnd?("Use a physical iPhone to share the screen and microphone.") }
    func stop() async { onReady = nil; onEnd = nil }
}
#endif
