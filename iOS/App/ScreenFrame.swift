import Accelerate
import CoreGraphics
import Foundation

/// Ignore blank transition frames. Never read labels or infer intent from pixels.
enum ScreenFrame {
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        // Zeroing weak pointer keys: O(1) lookup, no CGImage retention, no ABA address reuse.
        let values = NSMapTable<AnyObject, NSNumber>(
            keyOptions: [.weakMemory, .objectPointerPersonality],
            valueOptions: .strongMemory
        )
    }
    private static let cache = Cache()
    private static let gray = CGColorSpaceCreateDeviceGray()
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rgbaFormat = vImage_CGImageFormat(
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        colorSpace: Unmanaged.passUnretained(srgb),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        version: 0,
        decode: nil,
        renderingIntent: .defaultIntent
    )
    private static let lumaMatrix: [Int16] = [77, 150, 29, 0]

    static func hasContrast(_ image: CGImage) -> Bool {
        if let cached = cache.lock.withLock({ cache.values.object(forKey: image)?.boolValue }) {
            return cached
        }
        guard min(image.width, image.height) >= 200 else {
            cache.lock.withLock { cache.values.setObject(NSNumber(value: false), forKey: image) }
            return false
        }
        let result = fastContrast(image) ?? fallbackContrast(image)
        cache.lock.withLock { cache.values.setObject(NSNumber(value: result), forKey: image) }
        return result
    }

    private static func fastContrast(_ image: CGImage) -> Bool? {
        var format = rgbaFormat
        var src = vImage_Buffer()
        guard vImageBuffer_InitWithCGImage(&src, &format, nil, image, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        defer { free(src.data) }
        var scaled = vImage_Buffer()
        guard vImageBuffer_Init(&scaled, 80, 40, 32, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        defer { free(scaled.data) }
        guard vImageScale_ARGB8888(&src, &scaled, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        var luma = [UInt8](repeating: 0, count: 40 * 80)
        let err: vImage_Error = luma.withUnsafeMutableBytes { outRaw in
            guard let base = outRaw.baseAddress else { return kvImageMemoryAllocationError }
            var dst = vImage_Buffer(data: base, height: 80, width: 40, rowBytes: 40)
            return lumaMatrix.withUnsafeBufferPointer { mat in
                vImageMatrixMultiply_ARGB8888ToPlanar8(&scaled, &dst, mat.baseAddress!, 256, nil, 0, vImage_Flags(kvImageNoFlags))
            }
        }
        guard err == kvImageNoError else { return nil }
        return rangeAtLeast20(luma)
    }

    private static func fallbackContrast(_ image: CGImage) -> Bool {
        var values = [UInt8](repeating: 0, count: 40 * 80)
        let drawn = values.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 40, height: 80,
                                          bitsPerComponent: 8, bytesPerRow: 40,
                                          space: gray, bitmapInfo: 0) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 40, height: 80))
            return true
        }
        return drawn && rangeAtLeast20(values)
    }

    private static func rangeAtLeast20(_ bytes: [UInt8]) -> Bool {
        var lo: UInt8 = 255, hi: UInt8 = 0
        for b in bytes {
            if b < lo { lo = b }
            if b > hi { hi = b }
            if Int(hi) - Int(lo) >= 20 { return true }
        }
        return false
    }
}
