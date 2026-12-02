import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension BrickLink.Picture {
    /// Makes the white background of a BrickLink picture transparent and returns it as PNG.
    ///
    /// Only white connected to the image border is removed, so white parts (white bricks, stickers, highlights) stay
    /// opaque. The one-pixel rim around the cleared area is un-blended from white into partial alpha, keeping
    /// anti-aliased edges smooth instead of haloed. Returns `nil` when there is nothing to remove (no white border,
    /// already transparent) or the image can't be decoded — keep the original then.
    ///
    /// A few milliseconds for BrickLink's sizes (≤ 560×400), dominated by PNG decode/encode; the fill itself is one
    /// linear pass over the pixels.
    static func removingWhiteBackground(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let base = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = base.bindMemory(to: UInt8.self, capacity: width * height * 4)

        guard clearBackground(pixels, width: width, height: height) else { return nil }

        guard let result = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, result, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// Opaque pixels this close to white count as background. Strict, so the fill stops at the light grey outline
    /// BrickLink draws around white parts.
    static let backgroundThreshold: UInt8 = 248

    /// Flood-fills border-connected near-white pixels of a premultiplied RGBA buffer to transparent, then
    /// un-blends their neighbours from white. Returns whether anything changed.
    static func clearBackground(_ px: UnsafeMutablePointer<UInt8>, width: Int, height: Int) -> Bool {
        let count = width * height
        // 0 = untouched, 1 = background (cleared), 2 = queued
        var state = [UInt8](repeating: 0, count: count)
        var stack: [Int32] = []
        stack.reserveCapacity(width * 2 + height * 2)

        @inline(__always) func isBackground(_ i: Int) -> Bool {
            let p = i &* 4
            return px[p + 3] == 255 && min(px[p], px[p + 1], px[p + 2]) >= backgroundThreshold
        }
        @inline(__always) func visit(_ i: Int) {
            if state[i] == 0, isBackground(i) { state[i] = 2; stack.append(Int32(i)) }
        }

        for x in 0..<width { visit(x); visit((height - 1) * width + x) }
        for y in 0..<height { visit(y * width); visit(y * width + width - 1) }
        guard !stack.isEmpty else { return false }

        while let last = stack.popLast() {
            let i = Int(last)
            state[i] = 1
            let x = i % width
            if x > 0 { visit(i - 1) }
            if x < width - 1 { visit(i + 1) }
            if i >= width { visit(i - width) }
            if i < count - width { visit(i + width) }
        }

        for i in 0..<count where state[i] == 1 {
            let p = i &* 4
            px[p] = 0; px[p + 1] = 0; px[p + 2] = 0; px[p + 3] = 0
        }

        // Rim: a pixel blended over white is c = a·f + (1-a)·255. Taking as much white out as possible gives
        // alpha = 255 - min(c) and premultiplied colour c - min(c) — integer-only and exact for opaque input.
        for i in 0..<count where state[i] == 0 {
            let x = i % width
            let touchesBackground = (x > 0 && state[i - 1] == 1) || (x < width - 1 && state[i + 1] == 1)
                || (i >= width && state[i - width] == 1) || (i < count - width && state[i + width] == 1)
            let p = i &* 4
            guard touchesBackground, px[p + 3] == 255 else { continue }
            let m = min(px[p], px[p + 1], px[p + 2])
            px[p] -= m; px[p + 1] -= m; px[p + 2] -= m; px[p + 3] = 255 - m
        }
        return true
    }
}
