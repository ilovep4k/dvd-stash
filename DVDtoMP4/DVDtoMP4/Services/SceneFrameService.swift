import Foundation
import CryptoKit

/// One frame, N seconds into a finished scene file.
///
/// Deliberately NOT `ChapterThumbnailService`. That one exists because a VOB
/// cannot be seeked by timestamp — it reads exact cell byte offsets out of the
/// IFO and decodes forward, which is most of its size. A scene that has been
/// cut is an MKV or an MP4 with honest timestamps, so the whole apparatus
/// collapses to one `-ss`.
///
/// Scenes still only on the disc get no frames from here. They have no file to
/// seek, and reaching back into the disc for a scrub the shelf offers on every
/// card would put a mount and an IFO parse behind a mouse drag.
enum SceneFrameService {

    /// Where a poster frame comes from. Not the first frame: a scene starts on
    /// its fade-in, so frame zero is black almost by definition and a shelf of
    /// black rectangles says nothing about any of them.
    static let posterSecond = 5

    /// The same 720 px the disc frames use, for the same reason: it is a DVD
    /// frame's own width, and the card it lands on grows to 420 pt (840 px at
    /// 2×). 400 was sized for a 210 pt card and went soft the moment the
    /// window was wider than that.
    private static var width: Int { ChapterThumbnailService.frameWidth }

    /// Keyed by the file's PATH, not its name: two projects both have a
    /// "Scene 1", and a hash keeps one from serving the other's frames.
    ///
    /// nil when the vault is closed. Frames lifted out of a scene are exactly
    /// the thing the vault exists to hold, so there is no plaintext fallback.
    private static func directory(for file: URL) -> URL? {
        guard let root = LibraryStore.sceneFrames else { return nil }
        let digest = SHA256.hash(data: Data(file.path.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        return root.appendingPathComponent(String(name), isDirectory: true)
    }

    /// The width is in the NAME so that changing it invalidates the cache by
    /// simply never asking for the old file again.
    /// ponytail: the superseded frames are left on disk. They are ~10 KB each
    /// and this folder has no sweeper; add one if it ever shows up in a
    /// disk-usage complaint.
    private static func path(for file: URL, at second: Int) -> URL? {
        directory(for: file)?
            .appendingPathComponent(String(format: "w%d-s%05d.jpg", width, max(0, second)))
    }

    /// On disk already? Answers without touching ffmpeg, so a view body can
    /// ask on every redraw.
    static func cached(_ file: URL, at second: Int) -> URL? {
        guard let url = path(for: file, at: second) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Decode it, or hand back the copy already there.
    ///
    /// Returns nil rather than throwing: every caller is a thumbnail, and a
    /// thumbnail that cannot be made is a placeholder, not an error to report.
    @discardableResult
    static func frame(_ file: URL, at second: Int) async -> URL? {
        if let hit = cached(file, at: second) { return hit }
        guard FileManager.default.fileExists(atPath: file.path),
              let ffmpeg = FFmpegService.findInPath("ffmpeg"),
              let out = path(for: file, at: second) else { return nil }
        try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // -ss BEFORE -i: seeks by index instead of decoding up to the mark,
        // which is the difference between a scrub that keeps up with a drag
        // and one that takes ten seconds on a 20-minute scene.
        let arguments = ["-nostdin", "-ss", String(max(0, second)), "-i", file.path,
                         "-frames:v", "1", "-q:v", String(ImageOptimizer.ffmpegQuality),
                         "-vf", "scale=\(width):-2", "-y", out.path]
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = ffmpeg
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in
                // The exit code is not the answer here — this repo has been
                // caught by that before. A frame exists or it doesn't.
                continuation.resume(returning: FileManager.default
                    .fileExists(atPath: out.path) ? out : nil)
            }
            do { try process.run() } catch { continuation.resume(returning: nil) }
        }
    }
}
