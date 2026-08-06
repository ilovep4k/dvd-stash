import Foundation
import AppKit
import CryptoKit

/// Automated slideshow frame sampling with perceptual deduplication.
///
/// Samples a DVD photo gallery title at regular intervals, dedupes consecutive
/// near-identical frames using a 64-bit perceptual hash (8x8 grayscale with
/// average threshold), and caches the results for user selection.
///
/// The hard part — reading exact cell byte offsets from the IFO and decoding
/// frames off the VOBs — is reused from SceneContactSheet.
enum SlideshowSampler {
    enum SamplerError: LocalizedError {
        case noDuration(Int)

        var errorDescription: String? {
            switch self {
            case .noDuration(let title):
                return "Title \(title) has no duration in the disc scan — rescan the disc"
            }
        }
    }

    /// Sample a title at regular intervals, deduping with perceptual hashing.
    /// Returns unique frame URLs in order; already-cached frames are skipped
    /// on re-run. Progress fires per interval.
    static func sample(
        project: DVDProject,
        source: URL,
        title: HandBrakeTitle,
        intervalSeconds: Int = 5,
        onProgress: @MainActor @escaping (Double, String) -> Void
    ) async throws -> [URL] {
        let duration = title.duration
        // Returning [] here was indistinguishable from "sampled fine, found
        // nothing" — and the panel renders both as an empty panel. Say which.
        guard duration > 0 else { throw SamplerError.noDuration(title.index) }

        let sampleCount = max(1, Int(duration / Double(intervalSeconds)))
        let cacheDir = Self.cacheDir(project: project, title: title.index)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let service = ChapterThumbnailService()
        var frames: [URL] = []
        var lastHash: UInt64 = 0
        let minHashDistance = 8  // Hamming distance threshold; tweak if needed

        for i in 0..<sampleCount {
            if Task.isCancelled { break }

            // Sample at the middle of each interval slice (not on exact boundaries)
            // ponytail: split expression to avoid compiler type-check timeout
            let sliceIndex = Double(i) + 0.5
            let sliceCount = Double(sampleCount)
            let targetSeconds = Int(sliceIndex / sliceCount * duration)

            // Find which chapter this falls into
            var accumulated = 0.0
            var sampleChapter = 1
            var offsetInChapter = 0

            for chapter in title.chapters {
                if accumulated + chapter.duration > Double(targetSeconds) {
                    sampleChapter = chapter.index
                    offsetInChapter = max(0, targetSeconds - Int(accumulated))
                    break
                }
                accumulated += chapter.duration
            }

            do {
                let thumb = try await service.scrubFrame(
                    source: source,
                    titleIndex: title.index,
                    chapter: sampleChapter,
                    offsetSeconds: offsetInChapter,
                    chapterDuration: title.chapters.first(where: { $0.index == sampleChapter })?.duration ?? 0
                )

                // Compute perceptual hash
                guard let image = NSImage(contentsOf: thumb.url) else {
                    await MainActor.run { onProgress(Double(i + 1) / Double(sampleCount), "Failed to load frame") }
                    continue
                }

                let hash = Self.perceptualHash(image)

                // Keep frame if it's sufficiently different from the last kept frame
                if frames.isEmpty || hammingDistance(hash, lastHash) >= minHashDistance {
                    // Move to persistent cache with stable name
                    let cachePath = cacheDir.appendingPathComponent(
                        String(format: "sample_%03d.jpg", frames.count)
                    )
                    // copyItem REFUSES an existing destination, and this cache
                    // dir outlives the run — it is only cleared once photos are
                    // saved. So the second press threw on sample_000.jpg, the
                    // catch below swallowed it as "frame failed, continuing",
                    // and every frame after failed the same way: the sampler
                    // returned nothing and the button looked dead.
                    try? FileManager.default.removeItem(at: cachePath)
                    try FileManager.default.copyItem(at: thumb.url, to: cachePath)
                    frames.append(cachePath)
                    lastHash = hash
                }

                let keptCount = frames.count
                await MainActor.run {
                    onProgress(Double(i + 1) / Double(sampleCount), "Sampled \(keptCount) unique frames")
                }
            } catch {
                // One bad frame doesn't stop the run
                await MainActor.run { onProgress(Double(i + 1) / Double(sampleCount), "Frame \(i + 1) failed, continuing") }
                continue
            }
        }

        return frames
    }

    /// Perceptual hash: downscale to 8x8 grayscale, compute mean luminance,
    /// hash bits based on whether each pixel is above/below mean.
    static func perceptualHash(_ image: NSImage) -> UInt64 {
        let size = CGSize(width: 8, height: 8)
        let resized = NSImage(size: size)
        resized.lockFocus()
        image.draw(in: CGRect(origin: .zero, size: size))
        resized.unlockFocus()

        guard let tiff = resized.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return 0 }

        var pixels: [Double] = []
        for y in 0..<8 {
            for x in 0..<8 {
                let color = bitmap.colorAt(x: x, y: y) ?? .white
                // Grayscale: 0.299*R + 0.587*G + 0.114*B
                let gray = 0.299 * color.redComponent + 0.587 * color.greenComponent
                    + 0.114 * color.blueComponent
                pixels.append(gray)
            }
        }

        let mean = pixels.isEmpty ? 0.5 : pixels.reduce(0, +) / Double(pixels.count)
        var hash: UInt64 = 0
        for (i, pixel) in pixels.enumerated() {
            if pixel >= mean {
                hash |= (1 << i)
            }
        }
        return hash
    }

    /// Hamming distance between two 64-bit hashes (count of differing bits).
    private static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        var xor = a ^ b
        var count = 0
        while xor > 0 {
            count += Int(xor & 1)
            xor >>= 1
        }
        return count
    }

    /// Where cached samples for this title live.
    static func cacheDir(project: DVDProject, title: Int) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("slideshow-samples-\(project.folderURL.lastPathComponent)-t\(title)", isDirectory: true)
    }

    /// Clear cached samples.
    static func clearCache(project: DVDProject, title: Int) {
        let dir = cacheDir(project: project, title: title)
        try? FileManager.default.removeItem(at: dir)
    }
}

#if DEBUG
extension SlideshowSampler {
    static let selfTest: Void = {
        // Test Hamming distance on known hashes
        let hash1: UInt64 = 0b1010101010101010
        let hash2: UInt64 = 0b1010101010101011
        assert(hammingDistance(hash1, hash2) == 1, "Hamming distance for 1-bit diff should be 1")

        let hash3: UInt64 = 0b1111111111111111
        let hash4: UInt64 = 0b0000000000000000
        assert(hammingDistance(hash3, hash4) == 16, "Hamming distance for all bits different should be 16")

        let hash5: UInt64 = 0b1010101010101010
        assert(hammingDistance(hash5, hash5) == 0, "Hamming distance for identical hashes should be 0")
    }()
}
#endif
