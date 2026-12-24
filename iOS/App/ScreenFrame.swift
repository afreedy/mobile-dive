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

    static func hasContrast(_ image: CGImage) -> Bool {
        if let cached = cache.lock.withLock({ cache.values.object(forKey: image)?.boolValue }) {
            return cached
        }
        guard min(image.width, image.height) >= 200 else {
            cache.lock.withLock { cache.values.setObject(NSNumber(value: false), forKey: image) }
            return false
        }
        var values = [UInt8](repeating: 0, count: 40 * 80)
        let result = values.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 40, height: 80,
                                          bitsPerComponent: 8, bytesPerRow: 40,
                                          space: gray, bitmapInfo: 0) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 40, height: 80))
            return Int(bytes.max() ?? 0) - Int(bytes.min() ?? 0) >= 20
        }
        cache.lock.withLock { cache.values.setObject(NSNumber(value: result), forKey: image) }
        return result
    }
}
