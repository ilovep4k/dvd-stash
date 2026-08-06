import Foundation

// One project's files, read in a single pass and answered from memory.
//
// Measured on this library's NAS, cold:
//
//   one individual stat            ~4–5 ms   (local disk: ~0.05 ms)
//   one directory listing          ~13 ms
//   a whole project walked at once  15–316 ms, and it answers EVERYTHING
//
// That ratio is the entire problem. Nothing here is big — the metadata.md is
// four kilobytes — but every `fileExists` is a network round trip, and a
// SwiftUI body runs far more often than the person who wrote it imagines. A
// scenes list asking "how big is this file" per row, re-rendered a few times,
// is hundreds of round trips at 5 ms each, on the main thread, to draw a page
// whose contents fit in a few kilobytes.
//
// So: walk the project ONCE, keep the paths and sizes, and answer from RAM.
// SMB can batch a directory enumeration (that is what getattrlistbulk is);
// it cannot batch independent stats, which is why one walk beats fifty stats
// even though it reads strictly more.
//
// VIDEO_TS and AUDIO_TS are skipped. A VIDEO_TS holds dozens of 1 GB VOBs
// whose names nothing on the page ever asks about, and walking them is the
// one way to make this cost more than it saves.
enum ProjectSnapshot {

    private static let lock = NSLock()
    private static var cache: [String: Snapshot] = [:]

    struct Snapshot {
        /// Path → byte size. Directories are present with a size of -1, so
        /// "does this exist" and "how big is it" are one lookup.
        var sizes: [String: Int]

        func exists(_ url: URL) -> Bool { sizes[url.standardizedFileURL.path] != nil }

        func size(_ url: URL) -> Int? {
            let value = sizes[url.standardizedFileURL.path]
            return (value ?? -1) >= 0 ? value : nil
        }
    }

    /// The snapshot for whichever project owns `url`, if one has been taken.
    ///
    /// nil is not "no", it is "don't know" — every caller falls back to asking
    /// the filesystem, so a missing snapshot is slow rather than wrong. That
    /// distinction is the whole safety of this: a stale or absent cache can
    /// never invent a file or hide one, it can only fail to speed things up.
    static func of(_ url: URL) -> Snapshot? {
        guard let project = ProjectLayout.projectFolder(containing: url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return cache[project.standardizedFileURL.path]
    }

    /// Does this file exist? Snapshot first, filesystem if we have no snapshot.
    static func exists(_ url: URL) -> Bool {
        if let snapshot = of(url) { return snapshot.exists(url) }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Byte size, same rule.
    static func size(_ url: URL) -> Int? {
        if let snapshot = of(url), snapshot.exists(url) { return snapshot.size(url) }
        guard of(url) == nil else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    }

    /// Walk a project and remember it. Blocking — call it off the main thread.
    @discardableResult
    static func take(_ project: URL) -> Snapshot {
        let root = project.standardizedFileURL
        var sizes: [String: Int] = [:]
        let fm = FileManager.default
        var queue = [root]
        while let dir = queue.popLast() {
            let entries = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles])) ?? []
            for entry in entries {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDirectory = values?.isDirectory ?? false
                sizes[entry.standardizedFileURL.path] = isDirectory ? -1 : (values?.fileSize ?? 0)
                guard isDirectory else { continue }
                let name = entry.lastPathComponent.uppercased()
                if name == "VIDEO_TS" || name == "AUDIO_TS" { continue }
                queue.append(entry)
            }
        }
        let snapshot = Snapshot(sizes: sizes)
        lock.lock(); cache[root.path] = snapshot; lock.unlock()
        return snapshot
    }

    /// Forget a project — anything that WRITES into one must call this, or the
    /// page goes on showing the world as it was when you opened it.
    static func invalidate(_ project: URL) {
        let key = project.standardizedFileURL.path
        lock.lock(); cache[key] = nil; lock.unlock()
    }

    static func invalidateAll() {
        lock.lock(); cache.removeAll(); lock.unlock()
    }
}

#if DEBUG
extension ProjectSnapshot {
    static func selfTest() {
        let root = URL(fileURLWithPath: "/tmp/snapshot-selftest", isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        let scenes = root.appendingPathComponent("Scenes", isDirectory: true)
        let videoTS = root.appendingPathComponent("VIDEO_TS", isDirectory: true)
        try? fm.createDirectory(at: scenes, withIntermediateDirectories: true)
        try? fm.createDirectory(at: videoTS, withIntermediateDirectories: true)
        let scene = scenes.appendingPathComponent("Scene 1.mp4")
        try? Data(repeating: 7, count: 2048).write(to: scene)
        try? Data(repeating: 1, count: 99).write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

        let snapshot = take(root)
        assert(snapshot.exists(scene), "a file two levels down is found")
        assert(snapshot.size(scene) == 2048, "\(snapshot.size(scene) ?? -1)")
        assert(snapshot.exists(scenes), "directories are in it too")
        // A directory has no size — otherwise "how big is this" answers -1 for
        // a folder and something downstream formats it as a file size.
        assert(snapshot.size(scenes) == nil)
        assert(!snapshot.exists(scenes.appendingPathComponent("nope.mp4")))

        // VIDEO_TS is listed but never descended into: dozens of gigabyte VOBs
        // nothing on the page ever asks about.
        assert(snapshot.exists(videoTS), "the folder itself is known")
        assert(!snapshot.exists(videoTS.appendingPathComponent("VTS_01_1.VOB")),
               "its contents are deliberately not walked")

        // Unknown project must fall back rather than answer "no". A cache that
        // can say no about a file it never looked at is a cache that hides
        // files, and every caller here treats false as "not there".
        invalidateAll()
        assert(of(scene) == nil, "no snapshot means don't know")
        assert(exists(scene), "…so the filesystem is asked instead")
        assert(size(scene) == 2048)

        try? fm.removeItem(at: root)
    }
}
#endif
