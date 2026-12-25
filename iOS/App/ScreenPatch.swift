import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Small comparisons and the picture itself, using Accelerate/vImage without
/// the graphics chip, which iOS takes away from an app that isn't in front.
enum ScreenPatch {
    private static let gray = CGColorSpaceCreateDeviceGray()
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let jpegType = UTType.jpeg.identifier as CFString
    private static let rgbaFormat = vImage_CGImageFormat(
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        colorSpace: Unmanaged.passUnretained(srgb),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        version: 0,
        decode: nil,
        renderingIntent: .defaultIntent
    )
    /// ITU-R BT.601 integer luma weights for RGBX, BGRX, and XRGB (divisor=256).
    private static let lumaRGBA: [Int16] = [77, 150, 29, 0]
    private static let lumaBGRA: [Int16] = [29, 150, 77, 0]
    private static let lumaARGB: [Int16] = [0, 77, 150, 29]

    private enum ChannelOrder { case rgba, bgra, argb }

    /// Zero-copy access to a 32-bpp 8-bpc CGImage's backing pixel bytes when in a
    /// standard RGB byte order, avoiding a 4 MB `vImageBuffer_InitWithCGImage` copy
    /// on every frame diff and screenshot.
    private static func withDirect32(_ image: CGImage, _ body: (inout vImage_Buffer, ChannelOrder) -> Bool) -> Bool {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              let colorSpace = image.colorSpace, colorSpace.model == .rgb,
              let provider = image.dataProvider, let cfData = provider.data else { return false }
        let rowBytes = image.bytesPerRow
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, rowBytes >= width * 4,
              CFDataGetLength(cfData) >= rowBytes * height,
              let ptr = CFDataGetBytePtr(cfData) else { return false }
        let alpha = image.alphaInfo
        let order32Little = image.bitmapInfo.contains(.byteOrder32Little)
        let order: ChannelOrder
        switch alpha {
        case .premultipliedFirst, .first, .noneSkipFirst:
            order = order32Little ? .bgra : .argb
        case .premultipliedLast, .last, .noneSkipLast:
            order = order32Little ? .argb : .rgba
        default:
            return false
        }
        var buf = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: ptr),
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: rowBytes
        )
        return body(&buf, order)
    }

    /// Downscales a CGImage (or optional sub-rect without cropping copies) to `width x height`
    /// planar 8-bit luma using zero-copy Accelerate/vImage, falling back to CGContext only if needed.
    private static func downsampleLuma(_ image: CGImage, crop: CGRect? = nil, width: Int, height: Int) -> [UInt8]? {
        var directResult: [UInt8]?
        let usedDirect = withDirect32(image) { fullSrc, order in
            var src = fullSrc
            if let crop {
                let x = max(0, min(image.width - 1, Int(crop.minX)))
                let y = max(0, min(image.height - 1, Int(crop.minY)))
                let w = max(1, min(image.width - x, Int(crop.width)))
                let h = max(1, min(image.height - y, Int(crop.height)))
                src = vImage_Buffer(
                    data: fullSrc.data.advanced(by: y * fullSrc.rowBytes + x * 4),
                    height: vImagePixelCount(h),
                    width: vImagePixelCount(w),
                    rowBytes: fullSrc.rowBytes
                )
            }
            var scaled = vImage_Buffer()
            guard vImageBuffer_Init(&scaled, vImagePixelCount(height), vImagePixelCount(width), 32, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return false }
            defer { free(scaled.data) }
            guard vImageScale_ARGB8888(&src, &scaled, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return false }
            var luma = [UInt8](repeating: 0, count: width * height)
            let weights: [Int16] = switch order {
            case .rgba: lumaRGBA
            case .bgra: lumaBGRA
            case .argb: lumaARGB
            }
            let err: vImage_Error = luma.withUnsafeMutableBytes { outRaw in
                guard let base = outRaw.baseAddress else { return kvImageMemoryAllocationError }
                var dst = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                return weights.withUnsafeBufferPointer { mat in
                    vImageMatrixMultiply_ARGB8888ToPlanar8(&scaled, &dst, mat.baseAddress!, 256, nil, 0, vImage_Flags(kvImageNoFlags))
                }
            }
            if err == kvImageNoError { directResult = luma; return true }
            return false
        }
        if usedDirect, let directResult { return directResult }

        let targetImage = crop.flatMap { image.cropping(to: $0) } ?? image
        var format = rgbaFormat
        var src = vImage_Buffer()
        if vImageBuffer_InitWithCGImage(&src, &format, nil, targetImage, vImage_Flags(kvImageNoFlags)) == kvImageNoError {
            defer { free(src.data) }
            var scaled = vImage_Buffer()
            if vImageBuffer_Init(&scaled, vImagePixelCount(height), vImagePixelCount(width), 32, vImage_Flags(kvImageNoFlags)) == kvImageNoError {
                defer { free(scaled.data) }
                if vImageScale_ARGB8888(&src, &scaled, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError {
                    var luma = [UInt8](repeating: 0, count: width * height)
                    let err: vImage_Error = luma.withUnsafeMutableBytes { outRaw in
                        guard let base = outRaw.baseAddress else { return kvImageMemoryAllocationError }
                        var dst = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                        return lumaRGBA.withUnsafeBufferPointer { mat in
                            vImageMatrixMultiply_ARGB8888ToPlanar8(&scaled, &dst, mat.baseAddress!, 256, nil, 0, vImage_Flags(kvImageNoFlags))
                        }
                    }
                    if err == kvImageNoError { return luma }
                }
            }
        }
        var values = [UInt8](repeating: 0, count: width * height)
        let drawn = values.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: gray, bitmapInfo: 0) else { return false }
            context.interpolationQuality = .low
            context.draw(targetImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? values : nil
    }

    /// How different one spot is, from 0 to 255.
    static func change(_ old: CGImage, _ new: CGImage, x: Double, y: Double) -> Double? {
        guard let a = patch(old, x, y), let b = patch(new, x, y), a.count == b.count, !a.isEmpty else { return nil }
        let n = vDSP_Length(a.count)
        var fa = [Float](repeating: 0, count: a.count)
        var fb = [Float](repeating: 0, count: b.count)
        var diff = [Float](repeating: 0, count: a.count)
        vDSP_vfltu8(a, 1, &fa, 1, n)
        vDSP_vfltu8(b, 1, &fb, 1, n)
        vDSP_vsub(fb, 1, fa, 1, &diff, 1, n)
        vDSP_vabs(diff, 1, &diff, 1, n)
        var mean: Float = 0
        vDSP_meanv(diff, 1, &mean, n)
        return Double(mean)
    }

    private static func patch(_ image: CGImage, _ x: Double, _ y: Double) -> [UInt8]? {
        let w = Double(image.width), h = Double(image.height), across = w * 0.14, down = h * 0.05
        let box = CGRect(x: min(max(0, x * w - across / 2), w - across), y: min(max(0, y * h - down / 2), h - down), width: across, height: down).integral
        guard box.width >= 1, box.height >= 1 else { return nil }
        return downsampleLuma(image, crop: box, width: 16, height: 12)
    }

    /// The screen in 48 by 96 grays, without the status bar.
    static func outline(_ image: CGImage) -> [UInt8] {
        let top = image.height * 7 / 100
        let keep = image.height - top
        guard image.width > 0, keep > 0 else { return [] }
        return downsampleLuma(image, crop: CGRect(x: 0, y: top, width: image.width, height: keep), width: 48, height: 96) ?? []
    }

    /// A blinking cursor is too small to count. A checkbox or a digit isn't.
    static func differs(_ old: [UInt8], _ new: [UInt8]) -> Bool {
        guard old.count == new.count else { return true }
        let count = old.count
        var cells = 0
        return old.withUnsafeBufferPointer { aBuf in
            new.withUnsafeBufferPointer { bBuf in
                guard let a = aBuf.baseAddress, let b = bBuf.baseAddress else { return false }
                var i = 0
                while i + 16 <= count {
                    let va = SIMD16<Int16>(
                        Int16(a[i]), Int16(a[i + 1]), Int16(a[i + 2]), Int16(a[i + 3]),
                        Int16(a[i + 4]), Int16(a[i + 5]), Int16(a[i + 6]), Int16(a[i + 7]),
                        Int16(a[i + 8]), Int16(a[i + 9]), Int16(a[i + 10]), Int16(a[i + 11]),
                        Int16(a[i + 12]), Int16(a[i + 13]), Int16(a[i + 14]), Int16(a[i + 15])
                    )
                    let vb = SIMD16<Int16>(
                        Int16(b[i]), Int16(b[i + 1]), Int16(b[i + 2]), Int16(b[i + 3]),
                        Int16(b[i + 4]), Int16(b[i + 5]), Int16(b[i + 6]), Int16(b[i + 7]),
                        Int16(b[i + 8]), Int16(b[i + 9]), Int16(b[i + 10]), Int16(b[i + 11]),
                        Int16(b[i + 12]), Int16(b[i + 13]), Int16(b[i + 14]), Int16(b[i + 15])
                    )
                    let d = va &- vb
                    let mag = d.replacing(with: 0 &- d, where: d .< 0)
                    let mask = mag .> 10
                    if any(mask) {
                        for lane in 0..<16 where mask[lane] {
                            cells += 1
                            if cells >= 3 { return true }
                        }
                    }
                    i += 16
                }
                while i < count {
                    if abs(Int(a[i]) - Int(b[i])) > 10 {
                        cells += 1
                        if cells >= 3 { return true }
                    }
                    i += 1
                }
                return false
            }
        }
    }

    static func photo(_ image: CGImage, tall: Int = 896, quality: Double = 0.68) -> (data: Data, width: Int, height: Int)? {
        let ratio = min(1, Double(tall) / Double(max(image.width, image.height)))
        let width = Int(Double(image.width) * ratio), height = Int(Double(image.height) * ratio)
        guard width > 0, height > 0 else { return nil }
        let small: CGImage
        if width == image.width && height == image.height {
            small = image
        } else if let scaled = scaleRGB(image, width: width, height: height) {
            small = scaled
        } else {
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return nil }
            small = scaled
        }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, jpegType, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, small, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(target) ? (data as Data, width, height) : nil
    }

    private static func scaleRGB(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        var directOut: CGImage?
        let usedDirect = withDirect32(image) { src, _ in
            var dst = vImage_Buffer()
            guard vImageBuffer_Init(&dst, vImagePixelCount(height), vImagePixelCount(width), 32, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return false }
            let err = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            guard err == kvImageNoError else { free(dst.data); return false }
            var format = vImage_CGImageFormat(
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                colorSpace: Unmanaged.passUnretained(image.colorSpace ?? srgb),
                bitmapInfo: image.bitmapInfo,
                version: 0,
                decode: nil,
                renderingIntent: .defaultIntent
            )
            var cgErr: vImage_Error = kvImageNoError
            guard let result = vImageCreateCGImageFromBuffer(
                &dst, &format,
                { _, ptr in free(ptr) },
                nil,
                vImage_Flags(kvImageNoAllocate),
                &cgErr
            )?.takeRetainedValue(), cgErr == kvImageNoError else {
                free(dst.data)
                return false
            }
            directOut = result
            return true
        }
        if usedDirect, let directOut { return directOut }

        var format = rgbaFormat
        var src = vImage_Buffer()
        guard vImageBuffer_InitWithCGImage(&src, &format, nil, image, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        defer { free(src.data) }
        var dst = vImage_Buffer()
        guard vImageBuffer_Init(&dst, vImagePixelCount(height), vImagePixelCount(width), 32, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        let err = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
        guard err == kvImageNoError else { free(dst.data); return nil }
        var cgErr: vImage_Error = kvImageNoError
        guard let result = vImageCreateCGImageFromBuffer(
            &dst, &format,
            { _, ptr in free(ptr) },
            nil,
            vImage_Flags(kvImageNoAllocate),
            &cgErr
        )?.takeRetainedValue(), cgErr == kvImageNoError else {
            free(dst.data)
            return nil
        }
        return result
    }
}
