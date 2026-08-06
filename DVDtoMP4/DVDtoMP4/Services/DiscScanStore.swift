import Foundation

// What a Title IS — and where that answer is kept.
//
// See docs/adr/0002-marking-is-separate-from-rendering.md. A DVD's title list
// is mostly not the film: alongside the feature sit trailers, a bonus scene,
// and playlists that exist only so the disc's menu can jump around. The app
// used to drop all of it behind one invisible number (`minTitleDuration`), so
// a title that never appeared was indistinguishable from a title that didn't
// exist — and a real 25-second extra was gone with no way to notice.
//
// So every Title gets a Role, the app PROPOSES it, and the proposal is visible
// and overridable. Ripping covers everything not marked Junk.

enum TitleRole: String, Codable, CaseIterable {
    /// The film. One per disc.
    case feature
    /// Real content that isn't the feature: bonus scenes, trailers, BTS.
    case extra
    /// Not content: menu loops, phantom playlists, stubs.
    case junk

    var label: String {
        switch self {
        case .feature: "Feature"
        case .extra: "Extra"
        case .junk: "Junk"
        }
    }

    var symbol: String {
        switch self {
        case .feature: "star.fill"
        case .extra: "film"
        case .junk: "trash"
        }
    }
}

/// A Role plus why it was chosen. The reason is the point: it turns "this
/// title isn't in my rip" into "this title is a 41-chapter menu playlist".
struct TitleRoleChoice: Codable, Equatable {
    var role: TitleRole
    var reason: String
    /// Chosen by a person. Sticky — the proposal never overrides it.
    var userSet: Bool = false
}

extension TitleRole {
    /// Below this many seconds per chapter, with enough chapters to be sure,
    /// a title is a menu playlist rather than content. Measured across the
    /// library's cached scans: the three real phantoms sit at 5.8-5.9 s per
    /// chapter with 29-41 chapters (Harbour Lights 6's 243 s / 41 ch, Out
    /// Numbered 5's 176 s / 30 ch, Fennel Paperdolls 4's 167 s / 29 ch). The
    /// next-densest real title in the whole library is 1.65 ch/min — a wide
    /// enough gap that this needs no tuning knob.
    private static let phantomSecondsPerChapter = 15.0
    private static let phantomMinChapters = 10

    /// The app's opinion of every Title on a disc. Pure — the DEBUG self-test
    /// below pins it against real discs from this library.
    static func propose(titles: [HandBrakeTitle], mainFeature: Int,
                        minDuration: Int) -> [Int: TitleRoleChoice] {
        // HandBrake's own MainFeature agrees with "longest" on every disc in
        // this library; longest is the fallback when it reports -1.
        let feature = titles.first { $0.index == mainFeature }
            ?? titles.max { $0.duration < $1.duration }
        var out: [Int: TitleRoleChoice] = [:]
        for title in titles {
            out[title.index] = choice(for: title, isFeature: title.index == feature?.index,
                                      minDuration: minDuration)
        }
        return out
    }

    private static func choice(for title: HandBrakeTitle, isFeature: Bool,
                               minDuration: Int) -> TitleRoleChoice {
        if isFeature {
            return TitleRoleChoice(role: .feature, reason: "longest title on the disc")
        }
        if title.duration < Double(minDuration) {
            return TitleRoleChoice(role: .junk, reason: "under \(minDuration)s")
        }
        let chapters = title.chapters.count
        if chapters >= phantomMinChapters,
           title.duration / Double(chapters) < phantomSecondsPerChapter {
            return TitleRoleChoice(
                role: .junk,
                reason: "phantom playlist — \(chapters) chapters in \(Int(title.duration))s")
        }
        return TitleRoleChoice(role: .extra, reason: "not the feature")
    }
}

extension HandBrakeScanResult {
    /// Every title's Role: the proposal, with any human override on top.
    var effectiveRoles: [Int: TitleRoleChoice] {
        TitleRole.propose(titles: titles, mainFeature: mainFeature,
                          minDuration: AppSettings.shared.minTitleDuration)
            .merging(roles.filter(\.value.userSet)) { _, override in override }
    }

    /// What a rip covers: everything not marked Junk, in title order.
    var ripworthyTitles: [HandBrakeTitle] {
        let roles = effectiveRoles
        return titles.filter { roles[$0.index]?.role != .junk }
    }
}

// MARK: - The file on disk

/// One disc's scan, in that disc's project folder.
///
/// The disc's title list never changes, so scanning one is a permanent fact
/// about that DISC — but it lived in a cache belonging to this Mac, so a
/// reinstall or a second machine paid for hundreds of disc reads to relearn
/// it. The record now lives in `Metadata/scan-<disc>.json`, keyed by the
/// disc's identity rather than its path, so it survives being moved, renamed
/// or reorganised. The local library cache stays as a disposable accelerator.
enum DiscScanStore {
    /// Named after the disc itself, so a two-disc set needs no convention to
    /// keep them apart and a mismatch is visible in Finder.
    static func discName(for source: DVDSource) -> String {
        source.kind == .iso
            ? source.url.deletingPathExtension().lastPathComponent
            : source.url.lastPathComponent
    }

    static func file(project: URL, source: DVDSource) -> URL {
        ProjectLayout.scanFile(of: project, disc: discName(for: source))
    }

    /// The scan for this disc, or nil if there isn't one — or if the file
    /// describes a DIFFERENT disc, which is the whole reason identity is
    /// recorded. Proposed roles are recomputed on the way in; only human
    /// overrides are restored, so improving the rules improves old projects.
    static func load(project: URL, source: DVDSource) -> HandBrakeScanResult? {
        try? loadOrThrow(project: project, source: source)
    }

    /// Same, but says WHY it came back empty. "No record" and "the record is
    /// unreadable" look identical from the outside and cost very different
    /// things — the second one silently re-reads the disc, which is exactly
    /// the work this file exists to avoid.
    private static func loadOrThrow(project: URL, source: DVDSource) throws -> HandBrakeScanResult? {
        let url = file(project: project, source: source)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let record = try JSONDecoder().decode(Record.self, from: data)
        // A missing identity (unreadable source) can't disprove the record —
        // only a mismatch does.
        if let identity = DiscIdentity.of(source), let recorded = record.disc,
           identity != recorded { return nil }
        return record.toResult()
    }

    /// What a project's own folder had to say about its discs.
    struct Adoption {
        var scans: [URL: HandBrakeScanResult] = [:]
        /// Records that exist but could not be read. Worth saying out loud:
        /// silence here means a disc gets read again for no reason.
        var unreadable: [String] = []
    }

    /// Read every disc record a project has, and write one for any disc that
    /// has already been scanned but has no record yet. Pure file I/O — call it
    /// OFF the main actor: on the NAS each disc costs a file read plus the 2 KB
    /// identity read, and there are up to eight discs in a folder.
    ///
    /// Backfilling here is what carries the existing library across: those
    /// scans were paid for once already, and leaving them only in this Mac's
    /// cache is exactly the thing ADR 0001 exists to stop.
    ///
    /// It backfills SINGLE-disc folders only. Cache entries written before the
    /// multi-disc scan fix can pair one disc's path with another disc's title
    /// list — *Harbour Lights 6* had disc two's five titles filed under disc
    /// one — and a cached scan carries no identity to check that against. A
    /// record is permanent and portable, so it is only ever written from a
    /// scan we know belongs to the disc named on it. Multi-disc folders write
    /// theirs the next time they are actually read.
    static func loadAll(project: URL, sources: [DVDSource],
                        known: [URL: HandBrakeScanResult]) -> Adoption {
        var out = Adoption()
        for source in sources {
            // The record is read FIRST, even when this Mac already has a scan
            // in its cache. The cache is the accelerator, not the truth — and
            // it does not carry Role overrides reliably, so letting it win
            // meant a Role set by hand was proposed away on the next launch.
            do {
                if let stored = try loadOrThrow(project: project, source: source) {
                    out.scans[source.url] = stored
                    continue
                }
            } catch {
                out.unreadable.append("\(file(project: project, source: source).lastPathComponent): "
                                      + error.localizedDescription)
                continue
            }
            if let scan = known[source.url], sources.count == 1 {
                save(scan, project: project, source: source)
            }
        }
        return out
    }

    @discardableResult
    static func save(_ scan: HandBrakeScanResult, project: URL, source: DVDSource) -> Bool {
        ProjectLayout.ensureFolders(of: project)
        let record = Record(scan: scan, disc: DiscIdentity.of(source),
                            source: source.url.lastPathComponent)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else { return false }
        return (try? data.write(to: file(project: project, source: source), options: .atomic)) != nil
    }

    // Machine-written structured data is JSON (ADR 0001): nobody hand-edits a
    // chapter table, but a person should be able to open it and read it, hence
    // the pretty-printing and the role reasons written out in full.
    private struct Record: Codable {
        var disc: DiscIdentity?
        var source: String
        /// ISO 8601 text, not a `Date`. A Date needs the encoder and decoder to
        /// agree on a strategy, and when they silently didn't, every record
        /// failed to decode and every disc was read again — for a field nothing
        /// but a human ever looks at.
        var scannedAt: String
        var mainFeature: Int
        var titles: [Title]

        struct Title: Codable {
            var index: Int
            var duration: Double
            var role: String
            var reason: String
            var chosenByHand: Bool
            var chapters: [Chapter]
        }

        struct Chapter: Codable {
            var index: Int
            var start: Double
            var duration: Double
            var name: String?
        }

        init(scan: HandBrakeScanResult, disc: DiscIdentity?, source: String) {
            self.disc = disc
            self.source = source
            self.scannedAt = ISO8601DateFormatter().string(from: Date())
            self.mainFeature = scan.mainFeature
            let roles = scan.effectiveRoles
            self.titles = scan.titles.map { title in
                let choice = roles[title.index]
                return Title(
                    index: title.index,
                    duration: title.duration,
                    role: (choice?.role ?? .extra).rawValue,
                    reason: choice?.reason ?? "",
                    chosenByHand: choice?.userSet ?? false,
                    chapters: title.chapters.map {
                        Chapter(index: $0.index, start: $0.startTime,
                                duration: $0.duration, name: $0.name)
                    })
            }
        }

        func toResult() -> HandBrakeScanResult {
            var result = HandBrakeScanResult(
                titles: titles.map { t in
                    HandBrakeTitle(index: t.index, duration: t.duration,
                                   chapters: t.chapters.map {
                                       HandBrakeChapter(index: $0.index, startTime: $0.start,
                                                        duration: $0.duration, name: $0.name)
                                   })
                },
                mainFeature: mainFeature)
            for t in titles where t.chosenByHand {
                guard let role = TitleRole(rawValue: t.role) else { continue }
                result.roles[t.index] = TitleRoleChoice(role: role, reason: t.reason, userSet: true)
            }
            return result
        }
    }
}

#if DEBUG
extension TitleRole {
    /// Pinned against real discs in this library, read out of the scan cache.
    /// The numbers are measurements, not examples: change the rules and this
    /// says which disc stops being read correctly.
    static let selfTest: Void = {
        DiscIdentity.selfTest()
        func title(_ index: Int, _ duration: Double, _ chapters: Int) -> HandBrakeTitle {
            HandBrakeTitle(index: index, duration: duration,
                           chapters: (1...max(chapters, 1)).prefix(chapters).map {
                               HandBrakeChapter(index: $0, startTime: 0,
                                                duration: duration / Double(chapters), name: nil)
                           })
        }
        func roles(_ titles: [HandBrakeTitle], main: Int) -> [Int: TitleRoleChoice] {
            propose(titles: titles, mainFeature: main, minDuration: 30)
        }

        // Garden Party 4 — feature, one long extra, one 2-minute stub.
        let ghetto = roles([title(1, 5203, 21), title(2, 1664, 18), title(3, 121, 1)], main: 1)
        assert(ghetto[1]?.role == .feature)
        assert(ghetto[2]?.role == .extra)
        assert(ghetto[3]?.role == .extra, "a 2-minute title is content, not junk")

        // Harbour Lights 6 disc one — the phantom: 41 chapters in 243 seconds.
        let semen = roles([title(1, 2865, 7), title(2, 619, 6), title(3, 243, 41),
                           title(4, 33, 2), title(6, 5325, 34)], main: 6)
        assert(semen[6]?.role == .feature)
        assert(semen[3]?.role == .junk && semen[3]!.reason.contains("phantom"))
        assert(semen[1]?.role == .extra, "a 47-minute title is never junk")
        assert(semen[4]?.role == .extra, "33s clears the 30s floor")

        // Interstate Bables — main feature is title 6, not title 1, and the
        // 10s/12s stubs go.
        let babes = roles([title(1, 12, 1), title(5, 10, 1), title(6, 6684, 25),
                           title(7, 1256, 4), title(17, 626, 1)], main: 6)
        assert(babes[6]?.role == .feature)
        assert(babes[1]?.role == .junk && babes[5]?.role == .junk)
        assert(babes[17]?.role == .extra)

        // Overlanders 5 — 30 chapters in 176 s is a phantom; 23 chapters in
        // 53 minutes is a second feature-length title and must survive.
        let out = roles([title(1, 8836, 47), title(5, 176, 30), title(12, 3203, 23)], main: 1)
        assert(out[5]?.role == .junk)
        assert(out[12]?.role == .extra, "53 minutes of content is not a playlist")

        // No MainFeature reported: the longest title still leads.
        let unknown = roles([title(1, 100, 2), title(2, 9000, 12)], main: -1)
        assert(unknown[2]?.role == .feature)

        // A human override outlives a rescan; a proposal does not.
        var scan = HandBrakeScanResult(titles: [title(1, 9000, 12), title(2, 176, 30)],
                                       mainFeature: 1)
        scan.roles[2] = TitleRoleChoice(role: .extra, reason: "I want it", userSet: true)
        scan.roles[1] = TitleRoleChoice(role: .junk, reason: "stale proposal", userSet: false)
        assert(scan.effectiveRoles[2]?.role == .extra, "override must win")
        assert(scan.effectiveRoles[1]?.role == .feature, "stale proposal must not")
        assert(scan.ripworthyTitles.count == 2)
    }()
}
#endif
