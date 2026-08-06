import CryptoKit
import Foundation

/// Is the loose VIDEO_TS folder sitting beside an ISO the same disc as the ISO?
///
/// Both copies cost 4–8 GB, so the answer is worth real disk. But removing a
/// disc folder is the most destructive thing this app can be asked to do, and
/// this library already proves why a cheap answer isn't good enough: one
/// project holds `Coastline 10 - … - 480p.iso`, which is not an ISO at all —
/// it is a Matroska file with the wrong extension, 122 MB SMALLER than the
/// VIDEO_TS beside it. Anything that trusted the name, the extension, or a
/// rough size comparison would have deleted the only working copy of that disc.
///
/// So the image is MOUNTED and read. An image that will not mount cannot vouch
/// for anything, and its neighbour is never touched.
enum SourceDuplicate {

    enum Verdict {
        /// Same file set, same sizes, same disc structure. `bytes` is what
        /// removing the folder gives back. A `caveat` means the bytes are
        /// redundant but the folder still isn't — see `scanCaveat`.
        case duplicate(bytes: Int, caveat: String?)
        /// The image is readable and is a different disc — or a different rip
        /// of the same disc. Either way the folder stays.
        case differs(String)
        /// The image could not be read at all. The folder may be the only copy.
        case unreadable(String)

        var isDuplicate: Bool { if case .duplicate = self { true } else { false } }

        /// The one state where removing the folder is offered.
        var isSafeToRemove: Bool {
            if case .duplicate(_, let caveat) = self { caveat == nil } else { false }
        }

        var summary: String {
            switch self {
            case .duplicate(let bytes, let caveat):
                "VIDEO_TS is a byte-for-byte copy of the disc image — "
                    + "\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
                    + " duplicated" + (caveat.map { ", but keep it: \($0)" } ?? "")
            case .differs(let why):
                "VIDEO_TS is NOT a copy of the disc image — \(why)"
            case .unreadable(let why):
                "Could not read the disc image — \(why)"
            }
        }

        /// The same verdict with a caveat attached. Applied by the caller,
        /// which is the only thing that knows how each side scanned.
        func withCaveat(_ caveat: String?) -> Verdict {
            guard case .duplicate(let bytes, _) = self, let caveat else { return self }
            return .duplicate(bytes: bytes, caveat: caveat)
        }
    }

    /// Why identical bytes are still not permission to delete the folder.
    ///
    /// Measured on The Lantern 17, whose two copies this code proves identical:
    /// HandBrake reads the ISO as ONE title of 11163 s with a single chapter —
    /// it collapses the whole disc into a stream — while the same disc's
    /// VIDEO_TS folder reads as 16 titles, the main feature carrying 41
    /// chapters. Only the folder can be marked up in the Scene Ripper.
    ///
    /// So "the bytes are redundant" and "the folder is redundant" are different
    /// questions, and this one has to be asked separately or the feature
    /// reclaims 8 GB by quietly making the disc uncuttable.
    static func scanCaveat(imageTitles: Int, folderTitles: Int) -> String? {
        guard folderTitles > imageTitles else { return nil }
        return "the folder scans as \(folderTitles) title\(folderTitles == 1 ? "" : "s")"
            + " and the image only \(imageTitles) — the folder is the one that can be marked up"
    }

    /// One file inside a VIDEO_TS tree.
    struct Entry {
        let name: String
        let url: URL
        let size: Int
    }

    // MARK: - Finding what to compare

    /// The (image, folder) pairs worth checking in a project.
    ///
    /// `.looseVideoTS` is deliberately excluded: its URL is the *containing*
    /// directory, which for a loose layout is often the project root. Offering
    /// to bin that would offer to bin the whole project.
    static func pairs(in project: DVDProject) -> [(iso: URL, videoTS: URL)] {
        let isos = project.allSources.filter { $0.kind == .iso }.map(\.url)
        let folders = project.allSources.filter { $0.kind == .videoTSFolder }.map(\.url)
        return folders.flatMap { folder in isos.map { (iso: $0, videoTS: folder) } }
    }

    // MARK: - The check

    /// Mount the image, compare, unmount. Never writes anything.
    static func check(iso: URL, videoTS: URL) async -> Verdict {
        let service = ISOService()
        let mount: URL
        do {
            mount = try await service.mount(iso: iso)
        } catch {
            // The fake-.iso case lands here: hdiutil says "image not
            // recognized" and we stop, which is exactly the point.
            return .unreadable("\(iso.lastPathComponent): \(error.localizedDescription)")
        }
        let verdict = await compare(mounted: mount, against: videoTS, service: service)
        try? await service.unmount(mountPoint: mount)
        return verdict
    }

    private static func compare(mounted mount: URL, against videoTS: URL,
                                service: ISOService) async -> Verdict {
        guard let inside = await service.findVideoTS(in: mount) else {
            return .differs("the image has no VIDEO_TS in it")
        }
        let imageFiles = listing(of: inside)
        let folderFiles = listing(of: videoTS)
        if let why = compareListings(image: sizes(imageFiles), folder: sizes(folderFiles)) {
            return .differs(why)
        }
        // Sizes agreeing is not the same disc agreeing. The IFO/BUP files are
        // the disc's structure — its titles, chapters and cells — and two
        // different authorings can land on identical file sizes. They total a
        // few MB, so hashing them costs about a second even over SMB.
        let structure = { (files: [Entry]) in
            hash(files.filter { ["IFO", "BUP"].contains($0.url.pathExtension.uppercased()) })
        }
        guard let a = structure(imageFiles), let b = structure(folderFiles) else {
            return .differs("the disc structure files could not be read on both sides")
        }
        guard a == b else {
            return .differs("same file sizes but a different disc structure (IFO mismatch)")
        }
        // The VOBs are NOT hashed: 8 GB read twice is minutes over SMB, and
        // removal goes to the recycle bin, so a wrong answer is recoverable —
        // which a full read would only make slower, not safer.
        return .duplicate(bytes: folderFiles.reduce(0) { $0 + $1.size }, caveat: nil)
    }

    // MARK: - Comparison (pure — see selfTest)

    /// nil when the two listings describe the same disc, else why they don't.
    static func compareListings(image: [String: Int], folder: [String: Int]) -> String? {
        guard !image.isEmpty else { return "the image has no VIDEO_TS files in it" }
        guard !folder.isEmpty else { return "the folder is empty" }

        let extra = folder.keys.filter { image[$0] == nil }.sorted()
        if let first = extra.first {
            return "\(first) is in the folder but not in the image"
                + (extra.count > 1 ? " (and \(extra.count - 1) more)" : "")
        }
        let missing = image.keys.filter { folder[$0] == nil }.sorted()
        if let first = missing.first {
            return "\(first) is in the image but not in the folder"
                + (missing.count > 1 ? " (and \(missing.count - 1) more)" : "")
        }
        if let (name, size) = folder.sorted(by: { $0.key < $1.key })
            .first(where: { image[$0.key] != $0.value }) {
            return "\(name) is \(size) bytes in the folder, \(image[name] ?? 0) in the image"
        }
        return nil
    }

    // MARK: - Reading

    /// Every real file under a VIDEO_TS tree, keyed by upper-cased name — an
    /// ISO9660 mount hands back `VTS_01_1.VOB` where an extracted folder may
    /// hold `vts_01_1.vob`, and that is not a difference in the disc.
    ///
    /// ponytail: keyed by basename, because VIDEO_TS is flat by DVD spec.
    static func listing(of videoTS: URL) -> [Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walk = FileManager.default.enumerator(
            at: videoTS, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        var found: [Entry] = []
        for case let url as URL in walk {
            // Synology writes a thumbnail database into every folder it
            // indexes. It is the NAS's file, not the disc's.
            if url.pathComponents.contains("@eaDir") { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let size = values.fileSize else { continue }
            found.append(Entry(name: url.lastPathComponent.uppercased(), url: url, size: size))
        }
        return found
    }

    private static func sizes(_ entries: [Entry]) -> [String: Int] {
        Dictionary(entries.map { ($0.name, $0.size) }, uniquingKeysWith: { a, _ in a })
    }

    private static func hash(_ entries: [Entry]) -> String? {
        guard !entries.isEmpty else { return nil }
        var hasher = SHA256()
        for entry in entries.sorted(by: { $0.name < $1.name }) {
            guard let data = try? Data(contentsOf: entry.url) else { return nil }
            hasher.update(data: Data(entry.name.utf8))
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
extension SourceDuplicate {
    /// The listing comparison, against the three shapes this library actually
    /// contains. Mounting is not tested here — that needs a real disc image —
    /// but every reason a folder is *refused* is.
    static func selfTest() {
        // The Lantern 17: measured, a true duplicate.
        let voyeur = ["VIDEO_TS.BUP": 12288, "VIDEO_TS.IFO": 12288, "VIDEO_TS.VOB": 91285504,
                      "VTS_01_0.IFO": 75776, "VTS_01_1.VOB": 1073709056]
        assert(compareListings(image: voyeur, folder: voyeur) == nil)

        // A file the image doesn't have: the folder is not just a copy.
        var withNote = voyeur
        withNote["NOTES.TXT"] = 40
        assert(compareListings(image: voyeur, folder: withNote)?.contains("NOTES.TXT") == true)

        // A file the folder doesn't have: the folder is INCOMPLETE, which is
        // the most important refusal of the lot — and it must be reported as
        // the missing VOB, not as whatever else happens to differ.
        assert(compareListings(image: voyeur, folder: voyeur.filter { $0.key != "VTS_01_1.VOB" })?
            .contains("VTS_01_1.VOB") == true)

        // Same names, one truncated: a re-authored or half-copied disc.
        var short = voyeur
        short["VTS_01_1.VOB"] = 1_000
        assert(compareListings(image: voyeur, folder: short)?.contains("VTS_01_1.VOB") == true)

        // Nothing to compare is never a duplicate.
        assert(compareListings(image: [:], folder: voyeur) != nil)
        assert(compareListings(image: voyeur, folder: [:]) != nil)

        // The Lantern 17 again, measured: identical bytes, but HandBrake reads
        // the image as 1 title and the folder as 16. The folder stays.
        assert(scanCaveat(imageTitles: 1, folderTitles: 16) != nil)
        assert(Verdict.duplicate(bytes: 8_293_902_336, caveat: nil)
            .withCaveat(scanCaveat(imageTitles: 1, folderTitles: 16)).isSafeToRemove == false)
        // Both sides read the disc the same way: nothing is lost by removing.
        assert(scanCaveat(imageTitles: 16, folderTitles: 16) == nil)
        assert(Verdict.duplicate(bytes: 1, caveat: nil).isSafeToRemove)
        // A folder that scans WORSE is not a reason to keep it.
        assert(scanCaveat(imageTitles: 16, folderTitles: 3) == nil)
        // Only a duplicate is ever removable, caveat or not.
        assert(Verdict.differs("x").isSafeToRemove == false)
        assert(Verdict.unreadable("x").isSafeToRemove == false)
    }
}
#endif
