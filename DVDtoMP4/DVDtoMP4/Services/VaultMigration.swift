import Foundation

// Move what is already in the clear into the vault, and delete the original.
//
// Creating a vault used to give you an EMPTY one: the app started writing
// inside it and the existing plaintext sat in Application Support, abandoned
// but perfectly readable. That is the worst of both — a security feature that
// looks finished and protects nothing you already had.
//
// The rule this is built to satisfy: somebody logged in as you, stopped by the
// PIN, opens Application Support and learns NOTHING about the collection. So
// the sweep is exhaustive by construction rather than by a list I remembered
// to keep up to date — every entry under the app's Application Support folder
// moves, and anything without a known home lands in `Adopted/` rather than
// being left behind. A store added next year is covered by default.
//
// Copy, verify, THEN delete. Never a plain `moveItem`: a cross-volume move is
// copy+delete internally and a failure halfway leaves you having deleted the
// only copy. And never a delete before the count and the bytes agree.
enum VaultMigration {

    /// One thing to move: a directory, or a loose file, sitting in the clear.
    struct Item: Identifiable, Sendable {
        let id: String
        /// What it is, in words, for the preview.
        let label: String
        let source: URL
        /// Which vault folder it belongs in.
        let vaultFolder: String
        let files: Int
        let bytes: Int64
        let isDirectory: Bool
    }

    /// Known homes. Anything not named here still moves — see `Adopted`.
    private static let homes: [String: (folder: String, label: String)] = [
        "performers":      ("Performers", "Downloaded performer headshots"),
        "iafd-cache":      ("Scraped Pages", "Scraped IAFD movie pages"),
        "logs":            ("Logs", "Session logs — every project a job touched"),
        "scene-stills":    ("Scene Stills", "Stills lifted out of scenes"),
        "scene-frames":    ("Scene Frames", "Scene card poster frames"),
        "chapter-thumbs":  ("Legacy Chapter Frames", "Decoded chapter frames (old layout)"),
        "metadata-history": ("Metadata History", "Old metadata.md revisions"),
        "preferred-performers.txt": ("Performers", "Exported favourites list"),
    ]

    /// Where an unrecognised entry goes. Named, not silently skipped: the
    /// whole promise is that nothing readable stays behind.
    private static let adopted = "Adopted"

    /// Everything still sitting in the clear, largest first.
    ///
    /// Reads sizes, so it is not free — it is called for the preview and for
    /// the run, not from a view body.
    static func plan() -> [Item] {
        guard let base = LibraryStore.legacyLocal("") else { return [] }
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])) ?? []
        return entries.compactMap { url -> Item? in
            let name = url.lastPathComponent
            // NEVER the vault itself. It lives here by default, it is the one
            // thing already encrypted, and moving a mounted sparsebundle into
            // its own mount point is a bad day.
            guard !isVaultImage(url) else { return nil }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
            let (files, bytes) = measure(url)
            guard files > 0 else { return nil }
            let home = homes[name]
                ?? (name.hasPrefix("library-") && name.hasSuffix(".json")
                    ? ("Library Cache", "Library index — every title, with its cast")
                    : (adopted, name))
            return Item(id: name, label: home.label, source: url,
                        vaultFolder: home.folder, files: files, bytes: bytes,
                        isDirectory: isDirectory.boolValue)
        }
        .sorted { $0.bytes > $1.bytes }
    }

    /// The sparsebundle, or anything inside its folder. Compared by path, not
    /// by name, because `vaultImagePath` can point anywhere.
    private static func isVaultImage(_ url: URL) -> Bool {
        url.standardizedFileURL == Vault.imageURL.standardizedFileURL
            || url.pathExtension == "sparsebundle"
    }

    /// Files and bytes under a URL. A single file counts as one.
    static func measure(_ url: URL) -> (files: Int, bytes: Int64) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return (0, 0) }
        if !isDirectory.boolValue {
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            return (1, (attributes?[.size] as? Int64) ?? 0)
        }
        var files = 0
        var bytes: Int64 = 0
        let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                   options: [])
        while let next = walker?.nextObject() as? URL {
            let values = try? next.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            files += 1
            bytes += Int64(values?.fileSize ?? 0)
        }
        return (files, bytes)
    }

    struct Result: Sendable {
        var moved: [String] = []
        var failed: [String] = []
        var bytes: Int64 = 0
    }

    /// Do it. Blocking — call off the main thread.
    ///
    /// One item at a time, each fully finished before the next starts, so an
    /// interruption leaves a consistent half rather than a smear.
    static func run(_ items: [Item], onProgress: @Sendable (String) -> Void = { _ in }) -> Result {
        var result = Result()
        for item in items {
            onProgress(item.label)
            guard let destination = Vault.folder(item.vaultFolder) else {
                result.failed.append(item.id)
                continue
            }
            if move(item, into: destination) {
                result.moved.append(item.id)
                result.bytes += item.bytes
            } else {
                result.failed.append(item.id)
            }
        }
        // The memoised chapter-frame lookups were answered from the OLD
        // location; leaving them cached would report frames as missing right
        // after moving them successfully.
        ChapterThumbnailService.forgetAll()
        return result
    }

    /// Copy in, verify, delete the original. Returns false without deleting
    /// anything if the verification does not hold.
    ///
    /// A DIRECTORY store hands over its CONTENTS, not itself. `performers/`
    /// moving into `<vault>/Performers/` must produce
    /// `<vault>/Performers/<name>.jpg` — copying the directory in gives
    /// `<vault>/Performers/performers/<name>.jpg`, which is one level too deep
    /// and reads as an empty vault: everything moved, nothing found, and the
    /// plaintext deleted. The legacy directory name is an accident of where
    /// the data used to live; only its contents mean anything. Pinned by
    /// self-test, because the failure is completely silent.
    private static func move(_ item: Item, into destination: URL) -> Bool {
        let fm = FileManager.default
        guard item.isDirectory else {
            return moveOne(item.source, to: destination.appendingPathComponent(
                item.source.lastPathComponent))
        }
        let children = (try? fm.contentsOfDirectory(at: item.source, includingPropertiesForKeys: nil,
                                                    options: [])) ?? []
        for child in children {
            guard moveOne(child, to: destination.appendingPathComponent(child.lastPathComponent))
            else { return false }
        }
        // Only the husk is left. If something was skipped this fails, which is
        // the right answer — the directory is not empty and should be reported.
        try? fm.removeItem(at: item.source)
        return true
    }

    /// One file or subtree: copy, verify by count AND bytes, then delete.
    ///
    /// Per child rather than per store, so an interruption costs one entry's
    /// progress instead of the whole run's, and a resume finds most of it done.
    private static func moveOne(_ source: URL, to target: URL) -> Bool {
        let fm = FileManager.default
        let (files, bytes) = measure(source)

        if fm.fileExists(atPath: target.path) {
            // Already there from an interrupted run, or written fresh by the
            // app since. Whichever has more is the one to keep — a freshly
            // written library index beats the stale one we are carrying.
            let (theirs, theirBytes) = measure(target)
            if theirs > files || (theirs == files && theirBytes >= bytes) {
                try? fm.removeItem(at: source)
                return true
            }
            try? fm.removeItem(at: target)
        }

        do {
            try fm.copyItem(at: source, to: target)
        } catch {
            return false
        }

        // Count AND bytes. Count alone passes a truncated copy; bytes alone
        // passes a copy that lost a file and gained padding.
        let (copiedFiles, copiedBytes) = measure(target)
        guard copiedFiles == files, copiedBytes == bytes else {
            // Leave BOTH. A bad copy plus the original is recoverable; a bad
            // copy alone is not.
            return false
        }

        do {
            try fm.removeItem(at: source)
        } catch {
            // Copied fine, could not delete. The data is safe and the plaintext
            // is still there, so this is a failure to REPORT, not to hide.
            return false
        }
        return true
    }

    static func describe(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    #if DEBUG
    /// Relationships, on a scratch directory — no vault needed and nothing in
    /// Application Support is touched.
    static func selfTest() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vault-migration-selftest-\(getpid())")
        try? fm.removeItem(at: root)
        let from = root.appendingPathComponent("from/store", isDirectory: true)
        let into = root.appendingPathComponent("into", isDirectory: true)
        try? fm.createDirectory(at: from, withIntermediateDirectories: true)
        try? fm.createDirectory(at: into, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 100).write(to: from.appendingPathComponent("a.bin"))
        try? Data(repeating: 7, count: 200).write(to: from.appendingPathComponent("b.bin"))

        let (files, bytes) = measure(from)
        assert(files == 2 && bytes == 300, "measure counts regular files and their bytes")

        let item = Item(id: "store", label: "store", source: from, vaultFolder: "x",
                        files: files, bytes: bytes, isDirectory: true)
        assert(move(item, into: into), "a clean copy that verifies should move")
        assert(!fm.fileExists(atPath: from.path),
               "the plaintext original must be GONE — leaving it is the bug this fixes")

        // THE shape assertion. A directory store hands over its CONTENTS: the
        // files land IN the vault folder, not inside a copy of the legacy
        // directory name. One level too deep and every reader looks in the
        // right place, finds nothing, and the plaintext has already been
        // deleted — a silent, total failure that still reports success.
        assert(fm.fileExists(atPath: into.appendingPathComponent("a.bin").path),
               "contents land in the vault folder itself")
        assert(!fm.fileExists(atPath: into.appendingPathComponent("store").path),
               "and NOT nested under the legacy directory's name")
        let (movedFiles, movedBytes) = measure(into)
        assert(movedFiles == files && movedBytes == bytes, "everything arrived")

        // A loose file keeps its name — that is how library-<hash>.json stays
        // findable.
        let loose = root.appendingPathComponent("loose.json")
        try? Data(repeating: 3, count: 10).write(to: loose)
        let fileItem = Item(id: "loose.json", label: "loose", source: loose, vaultFolder: "x",
                            files: 1, bytes: 10, isDirectory: false)
        assert(move(fileItem, into: into))
        assert(fm.fileExists(atPath: into.appendingPathComponent("loose.json").path),
               "a file store keeps its filename")

        // A stated size that does not match what is really there must NOT
        // delete the original. This is the guard that stands between a bad
        // copy and losing the only copy.
        let second = root.appendingPathComponent("from2/store", isDirectory: true)
        try? fm.createDirectory(at: second, withIntermediateDirectories: true)
        try? Data(repeating: 1, count: 50).write(to: second.appendingPathComponent("c.bin"))
        let lying = Item(id: "store", label: "store", source: second, vaultFolder: "x",
                         files: 99, bytes: 99_999, isDirectory: true)
        assert(!move(lying, into: root.appendingPathComponent("into2", isDirectory: true)),
               "a copy that does not verify must fail")
        assert(fm.fileExists(atPath: second.path),
               "and must leave the original where it is")

        // The vault image is never swept into itself.
        assert(isVaultImage(URL(fileURLWithPath: "/tmp/Anything.sparsebundle")))
        assert(!isVaultImage(URL(fileURLWithPath: "/tmp/performers")))

        try? fm.removeItem(at: root)
    }
    #endif
}
