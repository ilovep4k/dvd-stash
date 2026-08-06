import Foundation

// Where a project keeps what the app has learned about it.
//
// See docs/adr/0001-project-data-lives-with-the-project.md. The short version:
// a disc's titles never change, so scanning one is a permanent fact about that
// DISC — but it has been stored as a fact about THIS MAC, in a cache in
// Application Support. A reinstall, a cache wipe or a second machine costs
// hundreds of disc reads to relearn something nobody needed to relearn.
//
// So the record moves into the project folder, and the local index is demoted
// to a disposable accelerator. Two rules follow and both matter:
//
//   1. READ both layouts, forever. 300 existing projects are not migrating on
//      their own, and this app already tolerates five different disc layouts —
//      one more is not the thing that breaks it.
//   2. IGNORE files you do not recognise. Processes may add files here freely,
//      which only works if older builds step over what they have never heard of
//      instead of choking or sweeping it away.
enum ProjectLayout {
    /// Everything the app has learned about a title. Visible on purpose — the
    /// point is that a person can open it and see what is there.
    static let folderName = "Metadata"
    /// Generated imagery inside it: chapter thumbnails, frame grabs.
    static let assetsFolderName = "Assets"

    static func metadataFolder(of project: URL) -> URL {
        project.appendingPathComponent(folderName, isDirectory: true)
    }

    static func assetsFolder(of project: URL) -> URL {
        metadataFolder(of: project).appendingPathComponent(assetsFolderName, isDirectory: true)
    }

    /// The film's facts. Lives in `Metadata/` now, but a project written before
    /// that keeps it at the root, so both are read and the newer one wins.
    static func metadataMarkdown(of project: URL) -> URL {
        let preferred = metadataFolder(of: project).appendingPathComponent("metadata.md")
        if FileManager.default.fileExists(atPath: preferred.path) { return preferred }
        let legacy = project.appendingPathComponent("metadata.md")
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : preferred
    }

    /// Where a NEW metadata.md should be written. Always the new location, so
    /// the layout converges as projects are touched rather than by a migration
    /// nobody asked for.
    static func metadataMarkdownForWriting(of project: URL) -> URL {
        metadataFolder(of: project).appendingPathComponent("metadata.md")
    }

    /// One disc's scan, named after the disc so a two-disc set needs no
    /// convention to keep them apart and a mismatch is visible in Finder.
    static func scanFile(of project: URL, disc: String) -> URL {
        metadataFolder(of: project)
            .appendingPathComponent("scan-\(safe(disc)).json")
    }

    /// Scene boundaries, performers and favourites — today's rip-choices.json.
    static func sceneFile(of project: URL) -> URL {
        metadataFolder(of: project).appendingPathComponent("scenes.json")
    }

    /// Lossless whole-title rips, beside the disc they came from.
    static let masterFolderName = "MKV"

    /// The folder that holds ONE disc: its Original, and its Masters.
    ///
    /// `Source/HARBOUR_LIGHTS_06_DISC_ONE/` — named after the Original itself,
    /// never a generic "Disc 1", so the folder says which disc it is even when
    /// two of them sit side by side. Derived from where the Original actually
    /// is, so it answers correctly for both the new layout and every old one:
    /// a disc still sitting at `Source/X.ISO` reports `Source/`, which is where
    /// its masters have always gone.
    static func discFolder(of source: DVDSource) -> URL {
        switch source.kind {
        case .iso, .videoTSFolder: source.url.deletingLastPathComponent()
        // The "source" IS the folder holding VIDEO_TS.IFO.
        case .looseVideoTS: source.url
        }
    }

    /// Where this disc's Masters live — ALWAYS one level inside a folder named
    /// for the disc, whether or not the Original has been moved into one yet.
    ///
    /// Never `Source/MKV` directly, and that is deliberate: projects in this
    /// library already keep SCENE masters there, and everything in that folder
    /// is treated as owing an MP4. A whole-title Master is an intermediate for
    /// cutting, not a deliverable, so dropping one in beside them would queue
    /// a 7 GB encode nobody asked for.
    static func masterFolder(of source: DVDSource, in project: URL) -> URL {
        let parent = discFolder(of: source)
        let name = discFolderName(of: source, in: project)
        let base = parent.lastPathComponent == name
            ? parent                                  // already has its own folder
            : parent.appendingPathComponent(name, isDirectory: true)
        return base.appendingPathComponent(masterFolderName, isDirectory: true)
    }

    private static let sourceRootNames: Set<String> = ["source", "sources"]

    /// The name a disc's own folder should have. From the Original's filename
    /// when it has one, so a two-disc set names itself and no convention has
    /// to be maintained; from the project otherwise.
    static func discFolderName(of source: DVDSource, in project: URL) -> String {
        if source.kind == .iso {
            return safe(source.url.deletingPathExtension().lastPathComponent)
        }
        // A VIDEO_TS tree has no filename of its own — its containing folder
        // named it, unless that folder is `Source/` or the project itself, in
        // which case there is only one disc here and the project names it.
        let holder = discFolder(of: source)
        let name = holder.lastPathComponent
        if sourceRootNames.contains(name.lowercased())
            || holder.standardizedFileURL == project.standardizedFileURL {
            return safe(project.lastPathComponent)
        }
        return safe(name)
    }

    @discardableResult
    static func ensureFolders(of project: URL) -> Bool {
        (try? FileManager.default.createDirectory(at: assetsFolder(of: project),
                                                  withIntermediateDirectories: true)) != nil
    }

    /// Does this folder hold pictures? `Screens`, `Images`, and this library's
    /// older `Pics`/`Photos` spellings.
    ///
    /// ONE rule, in one place, because two copies of it have already cost a
    /// bug: the detail page derived its Images sections with one spelling of
    /// this test and excluded them from the file list with another, so a
    /// project whose pictures lived in `Pics/` got neither a grid nor a list —
    /// the folder simply stopped existing on the page. The web viewer asking
    /// the same question would have been the third copy.
    /// `contains("screen")`, not `== "screens"`. Measured across the whole
    /// library on 2026-08-06 rather than reasoned about: the picture folders in
    /// it are `Screens` (41), `pics` (2), `<title> - Dvd Photos` (3),
    /// `DVD Images` (1) — and `_screens` (1), which an exact match missed, so
    /// that project's pictures were not drawn anywhere. Nothing else in the
    /// library contains "screen", and `Scenes` does not.
    static func isImagesFolder(_ name: String) -> Bool {
        let name = name.lowercased()
        return name.contains("photo") || name.contains("pic")
            || name.contains("screen") || name.contains("image")
    }

    /// Filename-safe, and stable: the same disc must produce the same name every
    /// time or the scan it points at is orphaned on the next launch.
    static func safe(_ name: String) -> String {
        let cleaned = name.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == " " ? ch : "-"
        }
        return String(cleaned).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Disc identity

/// What makes a disc *that* disc, independent of where it sits.
///
/// Deliberately NOT the path (reorganising or renaming would orphan the scan)
/// and NOT mtime+size as the old stamp was — mtime changes when a file is
/// copied, so restoring a backup or moving to a new NAS silently invalidated
/// every scan in the library. And deliberately not a full MD5: hashing 4-8 GB
/// over SMB would make *verifying* a scan as expensive as taking one, which
/// defeats the point.
///
/// ISO9660 puts a Primary Volume Descriptor at a fixed offset with the volume
/// identifier inside it. Reading it is one 2 KB read at a known offset — free,
/// even over SMB — and combined with the exact byte size it identifies a disc
/// well past any doubt in a personal collection.
struct DiscIdentity: Codable, Equatable {
    /// e.g. "GARDEN_PARTY_4". Empty for VIDEO_TS trees, which have no PVD.
    let label: String
    let bytes: Int
    /// How it was established, so a weaker match can be reported honestly.
    let kind: String

    var key: String { "\(label)|\(bytes)|\(kind)" }

    /// ISO9660: sector 16 is the Primary Volume Descriptor; the 32-byte volume
    /// identifier sits 40 bytes into it.
    private static let pvdOffset: UInt64 = 16 * 2048
    private static let volumeIDOffset: UInt64 = pvdOffset + 40
    private static let volumeIDLength = 32

    static func of(_ source: DVDSource) -> DiscIdentity? {
        let size = (try? FileManager.default.attributesOfItem(atPath: source.url.path)[.size] as? Int) ?? nil

        switch source.kind {
        case .iso:
            guard let bytes = size, bytes > Int(pvdOffset) else { return nil }
            let label = readVolumeLabel(source.url) ?? ""
            return DiscIdentity(label: label, bytes: bytes,
                                kind: label.isEmpty ? "iso-size" : "iso-pvd")

        case .videoTSFolder, .looseVideoTS:
            // No PVD to read. A VIDEO_TS tree is identified by the total size of
            // its IFO files plus the folder name — cheap, and stable unless the
            // rip itself changes.
            let dir = source.kind == .videoTSFolder
                ? source.url
                : source.url.appendingPathComponent("VIDEO_TS")
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
            let ifoBytes = files
                .filter { $0.pathExtension.lowercased() == "ifo" }
                .compactMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }
                .reduce(0, +)
            guard ifoBytes > 0 else { return nil }
            return DiscIdentity(label: source.url.deletingPathExtension().lastPathComponent,
                                bytes: ifoBytes, kind: "video_ts-ifo")
        }
    }

    private static func readVolumeLabel(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: volumeIDOffset)
        guard let data = try? handle.read(upToCount: volumeIDLength), data.count == volumeIDLength,
              let raw = String(data: data, encoding: .ascii) else { return nil }
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A PVD that isn't one reads as control characters or padding.
        return label.allSatisfy { $0.isLetter || $0.isNumber || "-_ .".contains($0) } && !label.isEmpty
            ? label : nil
    }
}

#if DEBUG
extension DiscIdentity {
    /// The naming has to be stable or a scan is orphaned on the next launch,
    /// and it has to survive the characters real disc names actually contain.
    static func selfTest() {
        assert(ProjectLayout.safe("HARBOUR_LIGHTS_06_DISC_ONE")
               == "HARBOUR_LIGHTS_06_DISC_ONE")
        assert(ProjectLayout.safe("Paper Dolls 1-12") == "Paper Dolls 1-12")
        assert(ProjectLayout.safe("Q&A: Disc/2") == "Q-A- Disc-2")
        assert(ProjectLayout.safe("Disc 1") == ProjectLayout.safe("Disc 1"),
               "naming must be deterministic")
        let a = DiscIdentity(label: "GARDEN_PARTY_4", bytes: 4_100_000_000, kind: "iso-pvd")
        let b = DiscIdentity(label: "GARDEN_PARTY_4", bytes: 4_100_000_000, kind: "iso-pvd")
        assert(a == b && a.key == b.key, "same disc must match itself")
        let moved = DiscIdentity(label: "GARDEN_PARTY_4", bytes: 4_100_000_001, kind: "iso-pvd")
        assert(a != moved, "a different disc must not match")

        // Every spelling this library actually uses reads as pictures — these
        // are measured folder names, not invented ones. `_screens` is the one
        // that mattered: it was missed by an exact `== "screens"`, so that
        // project's pictures appeared nowhere at all.
        // (The last is the shape three projects use — "<title> - Dvd Photos" —
        // with a synthetic title, per the no-real-names rule in AGENTS.md.)
        for name in ["Screens", "_screens", "pics", "DVD Images",
                     "Garden Party 4 - Dvd Photos"] {
            assert(ProjectLayout.isImagesFolder(name), "\(name) holds pictures")
        }
        // And the folders that carry the work must not be swallowed by it —
        // an Images grid drawn over Scenes/ would hide every rip in the project.
        for name in ["Scenes", "Source", "Metadata", "MKV", "Exported"] {
            assert(!ProjectLayout.isImagesFolder(name), "\(name) is not a picture folder")
        }
    }
}
#endif
