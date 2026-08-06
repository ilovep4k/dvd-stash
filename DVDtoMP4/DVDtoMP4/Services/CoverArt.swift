import AppKit
import CoreGraphics
import Foundation

// Trimming the white slab off downloaded cover art.
//
// Marketplace scans sometimes arrive with a band of paper white down one side —
// the scanner bed, not the sleeve. Cropping it is pixel work, so it happens
// here in CoreGraphics rather than by shelling out: ffmpeg's cropdetect hunts
// BLACK borders and needs a negate pass plus output parsing to do the same job
// less precisely.
enum CoverArt {

    /// A pixel counts as border white at or above this, per channel (0–255).
    /// Scans are never pure 255 — JPEG ringing and paper tint land in the 240s.
    static let whiteFloor = 238

    /// A row/column is border if this share of it is white. Not 100%: a stray
    /// dark speck on the scanner bed shouldn't anchor the whole edge.
    static let rowWhiteShare = 0.995

    /// Don't touch an image unless the border is a real slab — a couple of
    /// stray pale columns are the artwork, not the bed.
    static let minTrimFraction = 0.02

    /// The crop rect after white edges are removed, or nil when there's
    /// nothing worth taking off.
    static func whiteTrim(of image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        guard width > 32, height > 32,
              let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let rowStride = image.bytesPerRow
        let pixelStride = image.bitsPerPixel / 8
        guard pixelStride >= 3 else { return nil }

        func isWhite(x: Int, y: Int) -> Bool {
            let offset = y * rowStride + x * pixelStride
            return Int(bytes[offset]) >= whiteFloor
                && Int(bytes[offset + 1]) >= whiteFloor
                && Int(bytes[offset + 2]) >= whiteFloor
        }
        func columnIsWhite(_ x: Int) -> Bool {
            var white = 0
            for y in stride(from: 0, to: height, by: 2) where isWhite(x: x, y: y) { white += 1 }
            return Double(white) / Double((height + 1) / 2) >= rowWhiteShare
        }
        func rowIsWhite(_ y: Int) -> Bool {
            var white = 0
            for x in stride(from: 0, to: width, by: 2) where isWhite(x: x, y: y) { white += 1 }
            return Double(white) / Double((width + 1) / 2) >= rowWhiteShare
        }

        var left = 0, right = width - 1, top = 0, bottom = height - 1
        while left < right, columnIsWhite(left) { left += 1 }
        while right > left, columnIsWhite(right) { right -= 1 }
        while top < bottom, rowIsWhite(top) { top += 1 }
        while bottom > top, rowIsWhite(bottom) { bottom -= 1 }

        let trimmedWidth = right - left + 1, trimmedHeight = bottom - top + 1
        let removed = 1 - Double(trimmedWidth * trimmedHeight) / Double(width * height)
        // Nothing meaningful, or so much that the "border" was the picture.
        guard removed >= minTrimFraction, removed < 0.6,
              trimmedWidth > width / 3, trimmedHeight > height / 3 else { return nil }
        return CGRect(x: left, y: top, width: trimmedWidth, height: trimmedHeight)
    }

    /// Trim the file in place. Returns what came off, or nil if it was left
    /// alone — which is the answer for most covers.
    @discardableResult
    static func trimWhiteBorder(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let rect = whiteTrim(of: image),
              let cropped = image.cropping(to: rect) else { return nil }

        let rep = NSBitmapImageRep(cgImage: cropped)
        let isPNG = url.pathExtension.lowercased() == "png"
        // Medium, shared with everything else that writes a JPEG here. This
        // was 0.92, which meant a trim — a crop of a few hundred pixels —
        // rewrote the whole cover at near-lossless size.
        guard let data = rep.representation(
            using: isPNG ? .png : .jpeg,
            properties: isPNG ? [:] : [.compressionFactor: ImageOptimizer.quality])
        else { return nil }
        // Atomic: a half-written cover is worse than an untrimmed one.
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return "\(image.width)×\(image.height) → \(cropped.width)×\(cropped.height)"
    }

    #if DEBUG
    /// A synthetic cover with a white slab down the left: the trim must find
    /// exactly that slab and nothing else.
    static let selfTest: Void = {
        let width = 200, height = 300, slab = 40
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: slab, y: 0, width: width - slab, height: height))
        guard let image = ctx.makeImage(), let rect = whiteTrim(of: image) else {
            assertionFailure("white slab not detected")
            return
        }
        assert(Int(rect.minX) == slab, "trimmed at \(rect.minX), expected \(slab)")
        assert(Int(rect.width) == width - slab)
        assert(Int(rect.height) == height)
        // An image with no border must be left entirely alone.
        ctx.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let plain = ctx.makeImage() {
            assert(whiteTrim(of: plain) == nil)
        }
    }()
    #endif
}
