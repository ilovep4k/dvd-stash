import Foundation

// Nothing this app removes is deleted. It is moved.
//
// A Master is 4-8 GB and, once its MP4 exists, it has done its job — but
// "once its MP4 exists" is a judgement made by an encoder that can be wrong,
// and the disc read that produced the Master is the most expensive thing in
// the whole pipeline. So masters go to a bin inside the library, stay there
// for 30 days, and can be brought back with one click until then.
//
// The bin lives at `<libraryRoot>/.recycle/` for one specific reason: it is on
// the SAME VOLUME as the library, so binning a 7 GB file is a rename that
// takes no time and no network. A bin in ~/.Trash would copy every byte over
// SMB, which would make "tidy up" the slowest operation in the app.
enum RecycleBin {
    static let folderName = ".recycle"
    static let manifestName = "manifest.json"
    /// How long a binned file is kept. Long enough to notice a bad encode on
    /// something you only watch occasionally.
    static let purgeAfterDays = 30

    struct Entry: Codable, Identifiable {
        /// Unique on disk — two projects can both bin "Title 01 - 5203s.mkv".
        var id: String
        /// Where it came from, so Restore is exact.
        var originalPath: String
        var projectFolder: String
        var binnedAt: Date
        var bytes: Int

        var storedName: String { "\(id)-\(URL(fileURLWithPath: originalPath).lastPathComponent)" }
        var displayName: String { URL(fileURLWithPath: originalPath).lastPathComponent }
        var projectName: String { URL(fileURLWithPath: projectFolder).lastPathComponent }

        var age: Int {
            Calendar.current.dateComponents([.day], from: binnedAt, to: Date()).day ?? 0
        }
        var daysLeft: Int { max(0, RecycleBin.purgeAfterDays - age) }
    }

    static func folder(in libraryRoot: URL) -> URL {
        libraryRoot.appendingPathComponent(folderName, isDirectory: true)
    }

    // MARK: - Reading

    static func entries(in libraryRoot: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: manifest(in: libraryRoot)),
              let list = try? decoder.decode([Entry].self, from: data) else { return [] }
        return list.sorted { $0.binnedAt > $1.binnedAt }
    }

    static func totalBytes(in libraryRoot: URL) -> Int {
        entries(in: libraryRoot).reduce(0) { $0 + $1.bytes }
    }

    // MARK: - The safety rule

    /// May this Master be binned?
    ///
    /// Only when every Scene that came from it can still be watched — i.e. its
    /// MP4 exists. Binning a Master whose Scenes were never rendered makes
    /// those Scenes both unwatchable AND unrenderable, which is the one
    /// outcome this whole design exists to prevent (ADR 0002).
    static func canBin(master: URL, project: DVDProject) -> Bool {
        MP4EncodeService.mp4(for: master, finished: project.scenesFolder) != nil
    }

    // MARK: - Writing

    /// Move a file into the bin. Returns the entry, or nil with a reason.
    static func bin(_ file: URL, project: URL, libraryRoot: URL) -> (entry: Entry?, error: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return (nil, "already gone") }
        let bytes = size(of: file)
        let entry = Entry(id: UUID().uuidString.prefix(8).lowercased(),
                          originalPath: file.path,
                          projectFolder: project.path,
                          binnedAt: Date(),
                          bytes: bytes)
        let bin = folder(in: libraryRoot)
        do {
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try fm.moveItem(at: file, to: bin.appendingPathComponent(entry.storedName))
        } catch {
            return (nil, error.localizedDescription)
        }
        var all = entries(in: libraryRoot)
        all.append(entry)
        write(all, in: libraryRoot)
        return (entry, nil)
    }

    /// How much this entry is actually worth, file or folder.
    ///
    /// A whole VIDEO_TS tree can be binned now, and `attributesOfItem` on a
    /// directory reports the directory node — a few KB — so a folder holding
    /// 8 GB would have gone into the manifest as "8 KB reclaimed" and read as
    /// though binning it had achieved nothing.
    private static func size(of item: URL) -> Int {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: item.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else {
            return ((try? fm.attributesOfItem(atPath: item.path)[.size] as? Int) ?? nil) ?? 0
        }
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walk = fm.enumerator(at: item, includingPropertiesForKeys: keys) else { return 0 }
        var total = 0
        for case let url as URL in walk {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == true { total += values?.fileSize ?? 0 }
        }
        return total
    }

    /// Put a binned file back exactly where it came from.
    static func restore(_ entry: Entry, libraryRoot: URL) -> String? {
        let fm = FileManager.default
        let stored = folder(in: libraryRoot).appendingPathComponent(entry.storedName)
        let destination = URL(fileURLWithPath: entry.originalPath)
        guard fm.fileExists(atPath: stored.path) else {
            forget(entry, libraryRoot: libraryRoot)
            return "\(entry.displayName) is no longer in the bin"
        }
        // Something may have taken the name back in the meantime. Refuse
        // rather than overwrite — that file is somebody's work too.
        guard !fm.fileExists(atPath: destination.path) else {
            return "\(destination.lastPathComponent) already exists again — not overwritten"
        }
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try fm.moveItem(at: stored, to: destination)
        } catch {
            return error.localizedDescription
        }
        forget(entry, libraryRoot: libraryRoot)
        return nil
    }

    /// Delete one binned file for real.
    static func destroy(_ entry: Entry, libraryRoot: URL) {
        try? FileManager.default.removeItem(
            at: folder(in: libraryRoot).appendingPathComponent(entry.storedName))
        forget(entry, libraryRoot: libraryRoot)
    }

    /// Delete everything in the bin for real. Returns how many, and how much.
    @discardableResult
    static func empty(libraryRoot: URL) -> (count: Int, bytes: Int) {
        let all = entries(in: libraryRoot)
        let bytes = all.reduce(0) { $0 + $1.bytes }
        for entry in all {
            try? FileManager.default.removeItem(
                at: folder(in: libraryRoot).appendingPathComponent(entry.storedName))
        }
        write([], in: libraryRoot)
        return (all.count, bytes)
    }

    /// Delete what has been in the bin longer than the grace period.
    /// Returns what went, so it can be said out loud rather than happening
    /// silently — this is the one path that removes data without being asked.
    @discardableResult
    static func purgeExpired(libraryRoot: URL) -> [Entry] {
        let all = entries(in: libraryRoot)
        let expired = all.filter { $0.age >= purgeAfterDays }
        guard !expired.isEmpty else { return [] }
        for entry in expired {
            try? FileManager.default.removeItem(
                at: folder(in: libraryRoot).appendingPathComponent(entry.storedName))
        }
        write(all.filter { entry in !expired.contains { $0.id == entry.id } }, in: libraryRoot)
        return expired
    }

    // MARK: - Manifest

    private static func manifest(in libraryRoot: URL) -> URL {
        folder(in: libraryRoot).appendingPathComponent(manifestName)
    }

    private static func forget(_ entry: Entry, libraryRoot: URL) {
        write(entries(in: libraryRoot).filter { $0.id != entry.id }, in: libraryRoot)
    }

    private static func write(_ entries: [Entry], in libraryRoot: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: folder(in: libraryRoot),
                                                 withIntermediateDirectories: true)
        try? data.write(to: manifest(in: libraryRoot), options: .atomic)
    }

    /// Paired with the encoder above. A Date needs both sides to agree on a
    /// strategy, and when they silently didn't in DiscScanStore every record
    /// failed to load — same trap, so the pairing is explicit here.
    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

#if DEBUG
extension RecycleBin {
    /// Against real files in a temp directory — the rules are about what is on
    /// disk, so asserting on strings would prove nothing.
    static func selfTest() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("recycle-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("A Title", isDirectory: true)
        let masters = project.appendingPathComponent("Source/DISC/MKV", isDirectory: true)
        try? fm.createDirectory(at: masters, withIntermediateDirectories: true)
        let master = masters.appendingPathComponent("Title 01 - 5203s.mkv")
        try? Data("master".utf8).write(to: master)

        let (entry, error) = bin(master, project: project, libraryRoot: root)
        assert(error == nil && entry != nil)
        assert(!fm.fileExists(atPath: master.path), "binning MOVES the file")
        assert(entries(in: root).count == 1)
        // The bin is inside the library, so this was a rename, not a copy.
        assert(folder(in: root).path.hasPrefix(root.path))

        // Restore puts it back exactly where it was.
        assert(restore(entry!, libraryRoot: root) == nil)
        assert(fm.fileExists(atPath: master.path), "restore is exact")
        assert(entries(in: root).isEmpty)

        // Restoring over something that took the name back is refused.
        let (again, _) = bin(master, project: project, libraryRoot: root)
        try? Data("someone else's work".utf8).write(to: master)
        assert(restore(again!, libraryRoot: root) != nil, "must not overwrite")
        assert((try? Data(contentsOf: master)) == Data("someone else's work".utf8))

        // Nothing expires early.
        assert(purgeExpired(libraryRoot: root).isEmpty)
        assert(entries(in: root).count == 1, "a fresh entry survives a purge")

        // Empty is final, and says how much went.
        let (count, bytes) = empty(libraryRoot: root)
        assert(count == 1 && bytes > 0)
        assert(entries(in: root).isEmpty)
    }
}
#endif
