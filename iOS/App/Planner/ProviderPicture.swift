import CoreGraphics
import CoreText
import Foundation

/// A drawn keypad for testing a model. The six is off center, so a model that
/// counts differently misses it.
enum ProviderPicture {
    static let six = spot(2, 1)
    private static func spot(_ column: Int, _ row: Int) -> CGRect { CGRect(x: 0.08 + 0.3 * Double(column), y: 0.4 + 0.12 * Double(row), width: 0.24, height: 0.1) }
    static func keypad() -> Data? {
        let width = 472, height = 1024
        guard let page = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        page.setFillColor(CGColor(gray: 1, alpha: 1))
        page.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 46, nil)
        for (index, sign) in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"].enumerated() {
            let part = spot(index % 3, index / 3)
            let box = CGRect(x: part.minX * Double(width), y: (1 - part.maxY) * Double(height), width: part.width * Double(width), height: part.height * Double(height))
            page.setFillColor(CGColor(gray: 0.88, alpha: 1))
            page.fill(box)
            let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, sign as CFString, [kCTFontAttributeName: font] as CFDictionary)!)
            page.textPosition = CGPoint(x: box.midX - 13, y: box.midY - 16)
            CTLineDraw(line, page)
        }
        return page.makeImage().flatMap { ScreenPatch.photo($0)?.data }
    }
}
