import Foundation
import Observation

// A DVD project folder in the library, following the organize-dvd-collection
// conventions: "{Title} - {Performer(s)}" folder name, covers + metadata.md at
// the root, disc source in Source/ (or at the root, or a VIDEO_TS layout),
// exported video in Scenes/, imagery in Screens/. Ripped-only folders (no
// source) are still valid projects.

enum DVDSourceKind: String {
    case iso            // .iso disc image (root or Source/)
    case videoTSFolder  // VIDEO_TS/ subfolder
    case looseVideoTS   // VIDEO_TS.IFO/VOB files loose at the folder root

    var badge: String {
        switch self {
        case .iso: "ISO"
        case .videoTSFolder: "VIDEO_TS"
        case .looseVideoTS: "VTS files"
        }
    }
}

struct DVDSource {
    let kind: DVDSourceKind
    /// The most specific path: the .iso file, the VIDEO_TS directory, or (for
    /// loose files) the folder containing them. All are valid HandBrake inputs.
    let url: URL
}

@Observable
final class DVDProject: Identifiable {
    let id = UUID()
    let folderURL: URL

    // Parsed from the folder name: "Title - Performer, Performer - 60fps"
    var title: String = ""
    var performers: [String] = []
    var tags: [String] = []         // "60fps", "480p", ... from name components
    var year: Int?                  // "(YYYY)" in the title, when present

    var source: DVDSource?
    /// Other discs sitting in the same folder — "Paper Dolls 1-12" holds
    /// eight ISOs. Only `source` is the ACTIVE one (scanned, ripped); the
    /// rest are listed and can be switched to.
    var additionalSources: [DVDSource] = []
    var discs: [DVDProject] = []    // "Disc 1"/"DVD 2"-style child containers

    // Assets discovered at the project root
    var coverFront: URL?
    var coverBack: URL?
    var artwork: [URL] = []         // all root-level images incl. covers
    var sceneFiles: [URL] = []      // video in Scenes/ (and legacy Exported/)
    var metadataMD: URL?            // metadata.md when present
    /// Does metadata.md carry an IAFD scene breakdown? Recorded while the
    /// scanner is already reading the file for the search blob, so asking it
    /// for 300 projects (the notification bell does) costs nothing. It is the
    /// half a release lookup can't supply and the half rip naming depends on.
    var hasBreakdown = false
    var legacyTxtFiles: [URL] = []  // "Performer, 60fps.txt"-style notes
    /// Has the organize-dvd layout (any of Source/Scenes/Screens/Exported).
    var isOrganized = false
    /// Collection name when this title lives inside a "!"/"~" parent folder.
    var collection: String?
    /// Lowercased haystack for library search: folder name, title, performers,
    /// tags, collection, and the full metadata.md text (cast, studio, scenes).
    var searchBlob = ""
    /// Folder dates for library sorting (nil until the folder is (re)scanned
    /// with a build that captures them).
    var dateAdded: Date?
    var dateModified: Date?
    /// disc-info.md (machine-written by Scan Disc) and its parsed headline
    /// facts. `mainTitleVideo` ("29.970 fps, interlaced") is THE 60fps
    /// indicator: interlaced sources bob-deinterlace to 60; progressive stay 30.
    var discInfoMD: URL?
    var discSummary: String?
    var mainTitleVideo: String?

    /// Measured field cadence from the idet pixel probe ("interlaced",
    /// "telecine", "progressive"). The header flag in mainTitleVideo lies;
    /// this is what playback actually does. interlaced = real 60fps on
    /// deinterlace. Cache-only — survives via the library cache, probed
    /// once on first view.
    var fieldCadence: String?
    var fieldCadenceDetail: String?

    // Lazy HandBrake scan of the source — cached for the session
    var scan: HandBrakeScanResult?
    /// Every disc in this folder, keyed by source URL. A "Paper Dolls 1-12"
    /// holds eight ISOs and each one has its own titles; scanning only the
    /// active one left the other seven unknown until you switched to them.
    /// `scan` stays the ACTIVE disc's result so nothing downstream changes.
    var scansBySource: [URL: HandBrakeScanResult] = [:]

    /// Every disc this project owns, active one first, deduplicated — the
    /// cache has been known to carry the same extra ISO twice, and scanning
    /// a disc twice is a minute of NAS reads for nothing.
    var allSources: [DVDSource] {
        var seen = Set<URL>()
        return ((source.map { [$0] } ?? []) + additionalSources + discs.compactMap(\.source))
            .filter { seen.insert($0.url).inserted }
    }
    /// Every disc in this folder in a STABLE order — by path, never by which
    /// one happens to be selected. `allSources` puts the active disc first,
    /// which is exactly what anything durable must not be keyed on: it would
    /// make "disc 1" mean whichever disc you last clicked.
    var sourcesInDiscOrder: [DVDSource] { allSources.sorted { $0.url.path < $1.url.path } }

    /// Which disc's scene markup a screen is looking at.
    ///
    /// nil when the folder holds a single disc, so every rip-choices.json
    /// already in the library keeps the bare "tN" keys it has and nothing
    /// migrates.
    func choicesDisc(_ source: DVDSource?) -> RipChoicesStore.Disc? {
        let ordered = sourcesInDiscOrder
        guard ordered.count > 1, let source,
              let index = ordered.firstIndex(where: { $0.url == source.url }) else { return nil }
        return .init(name: source.url.deletingPathExtension().lastPathComponent,
                     isFirst: index == 0)
    }

    /// The disc the project page and the ripper are on right now.
    var activeChoicesDisc: RipChoicesStore.Disc? { choicesDisc(source) }

    /// Every scan this project holds, active disc included.
    ///
    /// `scan` and `scansBySource` are filled by different code paths and a
    /// cache entry written before `scansBySource` existed has only the former,
    /// so neither one alone answers "what has been read?" — asking the wrong
    /// one silently skips the active disc.
    var knownScans: [URL: HandBrakeScanResult] {
        var all = scansBySource
        if let source, let scan, all[source.url] == nil { all[source.url] = scan }
        return all
    }

    /// Set one title's ROLE by hand and write it to the disc's record.
    ///
    /// The one writer for the role half of a Kind. There are two places a
    /// person sets a Kind — the title list's menu and the Scene Ripper's
    /// picker — and they had two different implementations, only one of which
    /// saved. The other poked `scan.roles` in memory, and then only when an
    /// override already existed, so a title still carrying its proposal took
    /// no override at all and the choice was gone on the next look.
    ///
    /// Compares against `effectiveRoles`, not `roles`: the question is "is
    /// this different from what the title is NOW", proposal included.
    @discardableResult
    func persistRole(_ role: TitleRole, title index: Int, reason: String) -> Bool {
        guard let source, var scan else { return false }
        guard scan.effectiveRoles[index]?.role != role else { return false }
        scan.roles[index] = TitleRoleChoice(role: role, reason: reason, userSet: true)
        self.scan = scan
        scansBySource[source.url] = scan
        DiscScanStore.save(scan, project: folderURL, source: source)
        return true
    }

    /// Verdict on a VIDEO_TS folder sitting beside a disc image, and the
    /// folder it is about. Session-only and never cached: it is the basis for
    /// offering to remove 8 GB of the user's files, so it is re-earned by
    /// actually reading the image rather than remembered from a previous run.
    var duplicateVideoTS: URL?
    var duplicateVerdict: SourceDuplicate.Verdict?

    /// Source mtime+size the cached `scan` was taken from. Verified in the
    /// background after launch rather than during cache decode — the stat is
    /// a NAS round trip and there are one per scanned project.
    var scanStamp: String?
    var isScanning = false
    var scanError: String?

    init(folderURL: URL) {
        self.folderURL = folderURL
        self.title = folderURL.lastPathComponent
    }

    var displayName: String { folderURL.lastPathComponent }

    var hasSource: Bool { source != nil || discs.contains { $0.hasSource } }

    // Canonical layout. Scenes/ is the FINISHED shelf — the MP4s the encoder writes
    // back, plus Extras/ for BTS and trailers. The lossless masters this app
    // rips are intermediates, so they live with the disc they came from.
    var scenesFolder: URL { folderURL.appendingPathComponent("Scenes") }
    var extrasFolder: URL { scenesFolder.appendingPathComponent("Extras") }
    /// Lossless MKV masters — Source/MKV, beside the ISO.
    /// Where the lossless masters are. Source/MKV is what a rip WRITES, but
    /// real projects in this library also keep them in MKV/ or mkv/ at the
    /// root. Assuming the canonical shape made the encode backlog report
    /// "nothing to do" for projects that were full of masters — silently, which
    /// is the worst way to skip work.
    var mkvFolder: URL {
        let canonical = folderURL.appendingPathComponent("Source").appendingPathComponent("MKV")
        for candidate in [canonical,
                          folderURL.appendingPathComponent("MKV"),
                          folderURL.appendingPathComponent("mkv")]
        where Self.holdsMKV(candidate) {
            return candidate
        }
        return canonical
    }

    private static func holdsMKV(_ dir: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? [])
            .contains { $0.pathExtension.lowercased() == "mkv" }
    }
    /// Contact sheets / scene matrices (their own artifact, not per-file previews).
    var screensFolder: URL { folderURL.appendingPathComponent("Screens") }
    /// Box art variants, menu grabs, disc.jpg.
    var imagesFolder: URL { folderURL.appendingPathComponent("Images") }

    /// Where a master lives once ripped, honouring the legacy layout: folders
    /// built before Source/MKV existed keep their masters in Scenes/.
    var masterFolder: URL {
        Self.holdsMKV(scenesFolder) ? scenesFolder : mkvFolder
    }

    /// Artwork for the lightbox, covers first then everything else at the
    /// project root (dedup keeps order).
    var galleryImages: [URL] {
        var seen = Set<URL>()
        return ([coverFront, coverBack].compactMap { $0 } + artwork).filter { seen.insert($0).inserted }
    }

    // MKV is a SOURCE, not a deliverable: a lossless master is an
    // intermediate on the way to an MP4. A project with masters and no MP4s
    // is unfinished work, and the library should say so rather than treating
    // the two as interchangeable video.
    var exportedScenes: [URL] { sceneFiles.filter { $0.pathExtension.lowercased() == "mp4" } }
    var masterScenes: [URL] { sceneFiles.filter { $0.pathExtension.lowercased() == "mkv" } }

    /// Finished enough to stop thinking about: something has been exported.
    var isExported: Bool { !exportedScenes.isEmpty }

    /// Ripped but not yet transcoded — the state worth surfacing, because it
    /// means the disc is done and the encode isn't.
    ///
    /// The backlog is DERIVED, not a list with items in it: it is recomputed
    /// from what's on disk every time. So "clear it" can only mean "stop
    /// counting this one", which is what the marker below records. Nothing is
    /// deleted and the masters stay exactly where they are.
    var awaitingExport: Bool {
        !masterScenes.isEmpty && exportedScenes.isEmpty && !encodeDismissed
    }

    /// Marker file, not a preference: it belongs to the FOLDER, so it survives
    /// a rescan, a cache wipe, and being seen from another machine — all of
    /// which would resurrect a decision stored in UserDefaults.
    ///
    /// It lives in `Metadata/` rather than as a dotfile at the project root.
    /// "Belongs to the folder" was always the requirement; "is hidden at the
    /// top level" never was, and `Metadata/` is already where this app keeps
    /// its own bookkeeping — scan records, scenes.json, rip-choices.json — and
    /// is already excluded from the detail pane's folder sections.
    var encodeDismissedMarker: URL {
        ProjectLayout.metadataFolder(of: folderURL).appendingPathComponent("no-encode")
    }

    /// Where it used to live. Still READ, so a project marked before the move
    /// keeps its decision — losing one silently re-queues masters somebody
    /// said to leave alone, which is the one failure this marker exists to
    /// prevent.
    var legacyEncodeDismissedMarker: URL {
        folderURL.appendingPathComponent(".no-encode")
    }

    var encodeDismissed: Bool {
        EncodeDismissMarker.exists(encodeDismissedMarker)
            || EncodeDismissMarker.exists(legacyEncodeDismissedMarker)
    }

    var sourceBadge: String {
        if let source { return source.kind.badge }
        if !discs.isEmpty { return "\(discs.count) discs" }
        return sceneFiles.isEmpty ? "no source" : "ripped"
    }

    /// "60fps" / "30fps" pill + filter class: the measured verdict when the
    /// probe has run, the disc-info header flag as the guess until then.
    var fpsClass: String? {
        if let fieldCadence { return fieldCadence == "interlaced" ? "60fps" : "30fps" }
        guard let main = mainTitleVideo?.lowercased() else { return nil }
        if main.contains("interlaced") { return "60fps" }
        if main.contains("progressive") { return "30fps" }
        return nil
    }

    /// What the disc header CLAIMS ("interlaced"/"progressive") — its own
    /// pill, so a lying disc shows Progressive + 60fps side by side.
    var scanClass: String? {
        guard let main = mainTitleVideo?.lowercased() else { return nil }
        if main.contains("interlaced") { return "interlaced" }
        if main.contains("progressive") { return "progressive" }
        return nil
    }

    /// Tag-filter matching: fps/scan classes and source kind match exactly
    /// (blob substrings would false-positive — "poison" contains "iso", a
    /// disc summary can mention both interlaced and progressive titles);
    /// every other term is substring search over the blob.
    func matches(term: String) -> Bool {
        switch term {
        case "60fps", "30fps": fpsClass == term
        case "interlaced", "progressive": scanClass == term
        case "iso": source?.kind == .iso
        case "video_ts": source?.kind == .videoTSFolder || source?.kind == .looseVideoTS
        // "what's finished" / "what's still owed an encode"
        case "exported": isExported
        case "needs-mp4": awaitingExport
        case "no-scenes": sceneFiles.isEmpty
        default: searchBlob.contains(term)
        }
    }
}

/// `.no-encode` lookups, remembered.
///
/// `awaitingExport` asks this of every project with masters and no MP4, and
/// the queue panel asks `awaitingExport` of the whole library every time it
/// draws. Each miss is a `stat()` on the NAS over SMB — tens of milliseconds,
/// on the main thread. Multiplied by the backlog and by a progress bar
/// redrawing during an encode, THAT is what made the app unresponsive while
/// encoding, not the cores HandBrake was using.
///
/// Cheap to keep honest: the only writer is `setEncodeDismissed`, which
/// forgets the entry it just changed. A marker created behind the app's back
/// is picked up on the next launch.
enum EncodeDismissMarker {
    private static let lock = NSLock()
    private static var known: [URL: Bool] = [:]

    static func exists(_ marker: URL) -> Bool {
        lock.lock()
        if let hit = known[marker] { lock.unlock(); return hit }
        lock.unlock()
        let found = FileManager.default.fileExists(atPath: marker.path)
        lock.lock(); known[marker] = found; lock.unlock()
        return found
    }

    static func forget(_ marker: URL) {
        lock.lock(); known[marker] = nil; lock.unlock()
    }
}
