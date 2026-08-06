import Foundation
import AppKit
import CryptoKit

// Eight evenly-sampled frames from an exported MP4, cached on disk so they
// survive app relaunch. Openings fade in — a scene's first frame is black by
// definition — so frames skip the first and last 10% of the video's timeline.
//
// Keyed on video path + hash, so moving a scene folder between machines keeps
// the cache valid. Frames are generated lazily off the main actor; rows show
// placeholders until they arrive.

enum SceneStills {
    static let frameCount = 8

    /// Where frame `index` falls in the video, as a fraction of its duration.
    ///
    /// Extracted from `generate` so the self-test can call the code that
    /// actually runs. It previously re-derived this expression inline and
    /// asserted on its own copy, which tests the test.
    static func samplePosition(_ index: Int) -> Double {
        guard frameCount > 1 else { return 0.5 }
        return 0.1 + (Double(index) / Double(frameCount - 1)) * 0.8
    }

    /// URLs to the 8 cached frames, or placeholders if not yet generated.
    /// Index 0–7 maps to timeline position 0.0–1.0 (evenly spaced, excluding
    /// first and last 10%).
    static func frames(for video: URL) -> [URL] {
        guard let dir = cacheDir(video: video) else { return [] }
        return (0..<frameCount).map { index in
            dir.appendingPathComponent(String(format: "frame_%d.jpg", index))
        }
    }

    /// Load only the frames that exist on disk (no generation).
    ///
    /// ALWAYS `frameCount` entries, even with no vault and therefore no paths
    /// to look at. The count is the contract: `ProjectDetailView` renders
    /// `ForEach(0..<8)` and subscripts this array, so handing back an empty one
    /// is an index-out-of-range crash rather than a missing thumbnail. Fixed
    /// here, at the source, because three views read it.
    static func loadedFrames(for video: URL) -> [NSImage?] {
        let urls = frames(for: video)
        return (0..<frameCount).map { index in
            guard index < urls.count else { return nil }
            let url = urls[index]
            guard FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let image = NSImage(data: data)
            else { return nil }
            return image
        }
    }

    /// Generate all 8 frames and cache them. Frames are sampled at:
    /// 10% + (index/(frameCount-1)) * 80%, so frame 0 is at ~11% and frame 7
    /// at ~89%, skipping the fade-in and fade-out.
    static func generate(for video: URL) async {
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg")?.path,
              let dir = cacheDir(video: video) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Probe the video duration.
        guard let duration = await probeDuration(ffmpeg: ffmpeg, video: video),
              duration > 0 else { return }

        for index in 0..<frameCount {
            if Task.isCancelled { break }

            // Skip if already exists.
            let jpg = dir.appendingPathComponent(String(format: "frame_%d.jpg", index))
            if FileManager.default.fileExists(atPath: jpg.path) { continue }

            let seek = max(0, Int(Double(duration) * samplePosition(index)))

            // Use a temp file for the frame.
            let tempJpg = FileManager.default.temporaryDirectory
                .appendingPathComponent("frame_\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: tempJpg) }

            await runFFmpeg(ffmpeg, [
                "-nostdin", "-loglevel", "error",
                "-ss", String(seek),
                "-i", video.path,
                "-frames:v", "1",
                "-vf", "scale=320:-2",
                "-q:v", "31",
                "-y", tempJpg.path
            ])

            // Move to final location only if it was created.
            if FileManager.default.fileExists(atPath: tempJpg.path) {
                try? FileManager.default.moveItem(at: tempJpg, to: jpg)
            }
        }
    }

    // MARK: - Private

    /// In the vault, or nowhere. These are frames OUT OF THE FILMS — the most
    /// literal possible answer to "what is in this collection".
    private static func cacheDir(video: URL) -> URL? {
        guard let root = LibraryStore.sceneStills else { return nil }
        let key = "\(video.path)#stills"
        let hash = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16)
        return root.appendingPathComponent(String(hash), isDirectory: true)
    }

    /// Duration in seconds of the video file.
    private static func probeDuration(ffmpeg: String, video: URL) async -> Int? {
        await withCheckedContinuation { continuation in
            let process = Process()
            // Below the UI. These run while somebody is using the window, and
            // an encode or a batch of frame decodes that outranks the main
            // thread is an app that stops responding — which for this library
            // means not being able to close it when someone walks in.
            process.qualityOfService = .utility
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = [
                "-nostdin", "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1:nk=1",
                video.path
            ]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
                return
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let durationDouble = Double(text),
               durationDouble > 0 {
                continuation.resume(returning: Int(durationDouble))
            } else {
                continuation.resume(returning: nil)
            }
        }
    }

    private static func runFFmpeg(_ ffmpeg: String, _ arguments: [String]) async {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.qualityOfService = .utility
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume() }
        }
    }

    #if DEBUG
    static let selfTest: Void = {
        // The contract: eight points, in order, inside the middle 80% — a
        // scene opens on a fade, so sampling from 0 gives back black.
        let positions = (0..<frameCount).map(samplePosition)
        assert(positions.count == frameCount)
        assert(positions.first! >= 0.1 && positions.last! <= 0.9,
               "samples must stay inside the middle 80%: \(positions)")
        assert(zip(positions, positions.dropFirst()).allSatisfy { $0 < $1 },
               "samples must climb: \(positions)")
    }()
    #endif
}
