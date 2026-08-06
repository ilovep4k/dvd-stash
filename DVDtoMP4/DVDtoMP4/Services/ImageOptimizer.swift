import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Re-encode JPEGs the app writes at a medium quality.
//
// Cover art arrives from a scraper at whatever the source served — measured on
// this library, project-root artwork averages 1.3 MB a file and the worst are
// 30-40 MB. None of that resolution survives being drawn 300 pt wide, and the
// library is on a NAS, so every one of those bytes is read over SMB each time
// a page draws.
//
// Three rules, and each of them exists because the obvious version of this is
// destructive:
//
// 1. NEVER GROW A FILE. An already-compressed JPEG re-encoded usually comes out
//    BIGGER, so a naive "always re-encode" makes the library grow while
//    reporting that it optimized it.
// 2. Only rewrite when the saving is worth it. Without a floor this runs on
//    every organize and re-encodes the same file forever — JPEG is lossy, so
//    that is generational loss with no bottom. A file already near medium
//    saves nothing and is left completely alone.
// 3. JPEG only, in place. A PNG becomes a JPEG only by changing its extension,
//    which breaks the cover resolver, and PNG artwork in this library is the
//    scanned kind people keep on purpose.
enum ImageOptimizer {

    /// "Medium".
    ///
    /// 0.6 rather than the 0.45-0.5 that photo editors label medium: a cover
    /// opens full-window in the lightbox, where 0.5 shows visible blocking in
    /// flat colour. This still lands 4-6x under the 0.92 the trimmer used.
    static let quality: CGFloat = 0.6

    /// The same "medium", for ffmpeg.
    ///
    /// mjpeg's `-q:v` is a 2-31 scale where LOWER is better and the numbers do
    /// not line up with AppKit's 0-1 quality: 2 is ~95, 4 is ~88, 7 is ~78.
    /// Everything that decodes a frame to disk uses this, so there is one
    /// answer to "what quality does this app store images at" rather than a
    /// different hardcoded number in each service.
    static let ffmpegQuality = 7

    /// Don't rewrite unless at least this much comes off. See rule 2.
    static let minSaving = 0.15

    // Two deliberate exceptions, recorded here so "why isn't this medium?" has
    // an answer in the one place somebody will look:
    //
    // - `SceneContactSheet` stays at 0.95. Its cells are 480 px of noisy DVD
    //   source, which is where JPEG has least to work with — 0.85 was already
    //   measured as leaving visible blocking, so medium is well past the point
    //   it falls apart.
    // - `SceneThumbs` and `SceneStills` stay at `-q:v 31`. They are 320 px
    //   thumbnails already an order of magnitude below medium; "compressing"
    //   them harder saves bytes nobody has.

    struct Saving {
        let before: Int64
        let after: Int64
        var bytes: Int64 { before - after }
        var text: String {
            let f = ByteCountFormatter.string(fromByteCount:countStyle:)
            return "\(f(before, .file)) → \(f(after, .file))"
        }
    }

    /// Re-encode one file in place. Returns what came off, or nil when it was
    /// left alone — which is the answer for anything already reasonable.
    @discardableResult
    static func optimize(at url: URL) -> Saving? {
        guard isJPEG(url) else { return nil }
        let fm = FileManager.default
        guard let before = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64,
              before > 0 else { return nil }
        guard let data = try? Data(contentsOf: url),
              let shrunk = optimized(data, currentBytes: before) else { return nil }

        // Atomic: a half-written cover is worse than an unoptimised one.
        guard (try? shrunk.write(to: url, options: .atomic)) != nil else { return nil }
        return Saving(before: before, after: Int64(shrunk.count))
    }

    /// Re-encode bytes, or nil to keep what you have.
    ///
    /// `currentBytes` is what the caller would otherwise write, so a download
    /// can be optimised before it ever touches the disk.
    static func optimized(_ data: Data, currentBytes: Int64? = nil) -> Data? {
        let before = currentBytes ?? Int64(data.count)
        guard before > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }

        let rep = NSBitmapImageRep(cgImage: image)
        guard let out = rep.representation(using: .jpeg,
                                           properties: [.compressionFactor: quality])
        else { return nil }

        // Rules 1 and 2 together: bigger, or barely smaller, means leave it.
        let after = Int64(out.count)
        guard after < before, Double(before - after) / Double(before) >= minSaving else {
            return nil
        }
        return out
    }

    // There is deliberately no "optimize this whole project folder" helper.
    // Callers name the files they own — the canonical `cover-*` art and the
    // copy `useAsCover` just made. A folder sweep would also re-encode the
    // loose artwork and 20-40 MB scans people keep on purpose, and JPEG is a
    // one-way door.

    static func isJPEG(_ url: URL) -> Bool {
        ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
    }

    #if DEBUG
    /// Relationships, on a scratch directory. The three rules, because each one
    /// prevents a different kind of damage.
    static func selfTest() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("image-optimizer-selftest-\(getpid())")
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // A big noisy image, written at near-lossless quality — the shape a
        // scraped cover arrives in.
        let width = 700, height = 1000
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return }
        // Noise, not flat colour: a gradient compresses to almost nothing at
        // any quality and would make this test pass on an optimiser that did
        // nothing useful.
        var seed: UInt64 = 12345
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let v = Double((seed >> 33) % 1000) / 1000
                ctx.setFillColor(CGColor(red: v, green: 1 - v, blue: v * 0.5, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 2, height: 2))
            }
        }
        guard let image = ctx.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let fat = rep.representation(using: .jpeg, properties: [.compressionFactor: 1.0])
        else { return }

        let file = root.appendingPathComponent("cover-front.jpg")
        try? fat.write(to: file)
        let saving = optimize(at: file)
        assert(saving != nil, "a quality-1.0 cover has room to come off")
        if let saving {
            assert(saving.after < saving.before, "and the file must end up SMALLER")
            let now = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int64
            assert(now == saving.after, "the reported saving must be what is on disk")
        }

        // RULE 1 and 2: running again must do nothing at all. Without this the
        // same file is re-encoded on every organize — lossy each time, with no
        // bottom.
        let second = optimize(at: file)
        assert(second == nil, "an already-medium file must be left alone, not re-encoded")

        // RULE 3: a PNG is not touched, because converting it means renaming
        // it, and the cover resolver goes looking for the old name.
        let png = root.appendingPathComponent("art.png")
        try? (rep.representation(using: .png, properties: [:]) ?? Data()).write(to: png)
        let pngBefore = (try? fm.attributesOfItem(atPath: png.path))?[.size] as? Int64
        assert(optimize(at: png) == nil, "PNG is out of scope")
        let pngAfter = (try? fm.attributesOfItem(atPath: png.path))?[.size] as? Int64
        assert(pngBefore == pngAfter, "and must be byte-for-byte untouched")

        // Not an image at all: no crash, no write.
        let junk = root.appendingPathComponent("notreally.jpg")
        try? Data("this is not a jpeg".utf8).write(to: junk)
        assert(optimize(at: junk) == nil, "a file that isn't an image is left alone")
        assert((try? Data(contentsOf: junk)) == Data("this is not a jpeg".utf8),
               "and is not truncated by having been looked at")
    }
    #endif
}
