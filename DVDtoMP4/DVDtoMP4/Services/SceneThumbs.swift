import AppKit
import Foundation

// Preview frames for video files, held in MEMORY and nowhere else.
//
// They started as "<video stem>.jpg" beside each rip, which put a second file
// in every Scenes folder — and on SMB each one grew a 4 KB "._" AppleDouble
// twin, so five scenes read as twenty files in a phone's file browser. Moving
// them to Application Support only relocated the problem: hundreds of small
// images sitting on the Mac, indexed and searchable, outliving the app.
//
// Measured on the NAS, a frame costs 0.70 s cold and 0.05 s warm — a whole
// folder in half a second. That is cheap enough that storing them anywhere is
// a waste: ffmpeg pipes one JPEG to stdout, it lives in an NSCache for the
// session, and it is gone when the app quits. Nothing to clean up, nothing to
// find, nothing to index.
//
// ponytail: a disk cache would only pay off if this were slow. It isn't.
enum SceneThumbs {

    /// Frames decoded this session. NSCache evicts under memory pressure and
    /// costs a fraction of a second to refill.
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 400
        return cache
    }()

    /// Already-decoded frame, if this video has one in memory.
    static func cached(for video: URL) -> NSImage? {
        cache.object(forKey: video as NSURL)
    }

    /// Decode one frame — 60 s in, or 5 s for a clip too short for that —
    /// scaled to thumbnail size. Off the main actor; the JPEG never touches
    /// disk, it comes back down a pipe.
    static func frame(for video: URL) async -> NSImage? {
        if let hit = cached(for: video) { return hit }
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg")?.path else { return nil }
        for seek in ["60", "5"] {
            guard let data = await pipeJPEG(ffmpeg: ffmpeg, video: video, seek: seek),
                  let image = NSImage(data: data)
            else { continue }
            cache.setObject(image, forKey: video as NSURL)
            return image
        }
        return nil
    }

    /// A folder's legacy sibling JPG (<stem>.jpg), from when frames were
    /// written next to the video. Hundreds of folders still have these; they
    /// keep working until the folder is tidied.
    static func legacySibling(for video: URL) -> URL? {
        let jpg = video.deletingPathExtension().appendingPathExtension("jpg")
        return FileManager.default.fileExists(atPath: jpg.path) ? jpg : nil
    }

    /// The same frame as `frame(for:)`, but as the JPEG bytes ffmpeg produced.
    ///
    /// For the remote viewers, which need to SEND a picture, not draw one. Going
    /// through NSImage would decode the JPEG and re-encode it for no reason —
    /// and NSImage is AppKit, which the server has no business touching from
    /// its own queue. A folder's legacy sibling `<stem>.jpg` wins when it
    /// exists: hundreds of folders still have one, and reading it beats
    /// spawning ffmpeg.
    static func jpegData(for video: URL) async -> Data? {
        if let sibling = legacySibling(for: video), let data = try? Data(contentsOf: sibling) {
            return data
        }
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg")?.path else { return nil }
        for seek in ["60", "5"] {
            if let data = await pipeJPEG(ffmpeg: ffmpeg, video: video, seek: seek) { return data }
        }
        return nil
    }

    private static func pipeJPEG(ffmpeg: String, video: URL, seek: String) async -> Data? {
        await withCheckedContinuation { continuation in
            let process = Process()
            // Below the UI. These run while somebody is using the window, and
            // an encode or a batch of frame decodes that outranks the main
            // thread is an app that stops responding — which for this library
            // means not being able to close it when someone walks in.
            process.qualityOfService = .utility
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            // Aggressive compression on purpose — this is a 56 pt row icon.
            process.arguments = ["-nostdin", "-v", "error", "-ss", seek, "-i", video.path,
                                 "-frames:v", "1", "-vf", "scale=320:-2", "-q:v", "31",
                                 "-f", "image2", "-c:v", "mjpeg", "pipe:1"]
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
            continuation.resume(returning: data.isEmpty ? nil : data)
        }
    }
}

// MARK: - AppleDouble sidecars

enum AppleDouble {

    /// Strip what macOS would spill into a "._" file, and delete the one it
    /// already wrote. Every file this app writes into the library gets this:
    /// macOS 14+ stamps `com.apple.provenance` on anything its processes
    /// create, SMB can't store an xattr natively, and the share ends up with a
    /// 4 KB "._name" beside every real file.
    static func strip(_ url: URL) {
        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        process.arguments = ["-c", url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: sidecar(of: url))
    }

    /// The "._name" beside a file.
    static func sidecar(of url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("._" + url.lastPathComponent)
    }

    /// Hidden files nobody put there on purpose.
    ///
    /// Measured across this library: 795 "._*" resource-fork sidecars, which
    /// SMB cannot store as xattrs and so spills beside every real file, and 20
    /// .DS_Store holding Finder window positions.
    ///
    /// A NAME LIST, not "everything hidden", and the keep side is the half
    /// that matters. Three kinds of dotfile here change behaviour or serve a
    /// workflow by existing:
    ///
    ///   .no-encode        this project says stop counting my masters
    ///   .dvdtomp4-scenes  this folder says it holds scenes
    ///   .folder_updated.txt  NOT ours. The user's JDownloader script writes it
    ///                     to bump the PARENT folder's mtime, because saving
    ///                     into a subfolder leaves the project folder's own
    ///                     timestamp untouched and "sort by recently modified"
    ///                     then shows nothing changed. That is this app's own
    ///                     LibrarySort.dateModified, so deleting these would
    ///                     break a sort order in this very window.
    ///
    /// The first two live with the folder precisely so they survive a rescan,
    /// a cache wipe and being read from another machine. The self-test pins
    /// that none of the three is ever returned as junk.
    static let keep: Set<String> = [".no-encode", ".dvdtomp4-scenes", ".folder_updated.txt"]

    static func isJunk(_ name: String) -> Bool {
        guard !keep.contains(name) else { return false }
        return name.hasPrefix("._") || name == ".DS_Store"
    }

    /// One directory (Synology's @eaDir must never be walked).
    static func clutter(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { isJunk($0.lastPathComponent) }
    }

    /// The whole project tree.
    ///
    /// The per-folder version above is wired to one button on one section, so
    /// the 795 sidecars scattered through Source/, Scenes/ and Screens/ were
    /// never reachable from it — the tidy that existed could only ever clean
    /// the folder you were looking at.
    static func clutter(under root: URL) -> [URL] {
        var found: [URL] = []
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                       options: [.skipsPackageDescendants]) else { return [] }
        for case let url as URL in walk {
            if url.lastPathComponent == "@eaDir" {
                walk.skipDescendants()
                continue
            }
            if isJunk(url.lastPathComponent) { found.append(url) }
        }
        return found
    }

    #if DEBUG
    static let selfTest: Void = {
        assert(isJunk("._Something"))
        assert(isJunk(".DS_Store"))
        // The ones that do a job by existing. A tidy that eats .no-encode
        // silently re-queues masters somebody said to leave alone; one that
        // eats .folder_updated.txt breaks sort-by-recently-modified.
        for marker in keep { assert(!isJunk(marker), "tidy would delete \(marker)") }
        // Real files are never junk, whatever they are called.
        assert(!isJunk("metadata.md"))
        assert(!isJunk("cover-front.jpg"))
        assert(!isJunk(".part.Scene 1.mp4"), "an in-flight encode is not clutter")
    }()
    #endif
}
