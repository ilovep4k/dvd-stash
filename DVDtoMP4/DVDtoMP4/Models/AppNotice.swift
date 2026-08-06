import Foundation

// The bell.
//
// Two sections, because events and conditions behave differently and mixing
// them is how these panels rot:
//
//   RECENT          — what happened. Ordered by when, never expires, and can be
//                     dismissed because reading it IS dealing with it.
//   NEEDS ATTENTION — what is still true. Derived live and NOT dismissible: a
//                     row leaves when the thing is fixed, not when it is
//                     acknowledged. A dismissible condition is a lie the panel
//                     tells you the second time you look at it.
//
// Everything here comes from what is already in memory. Drawing the panel must
// not read 300 folders over SMB, so "does this have a scene breakdown" is a
// flag the scanner set while it had metadata.md open anyway.

enum NoticeKind: String, CaseIterable {
    case noBreakdown
    case needsMP4
    case notScanned
    case notOrganized
    case noMetadata

    /// Most actionable first. The breakdown leads because rip naming depends
    /// on it — everything downstream of a missing one comes out named wrong.
    var rank: Int {
        switch self {
        case .noBreakdown: 0
        case .needsMP4: 1
        case .notScanned: 2
        case .noMetadata: 3
        case .notOrganized: 4
        }
    }

    var title: String {
        switch self {
        case .noBreakdown: "No scene breakdown"
        case .needsMP4: "Ripped, no MP4"
        case .notScanned: "Disc never scanned"
        case .noMetadata: "No metadata"
        case .notOrganized: "Never organized"
        }
    }

    var symbol: String {
        switch self {
        case .noBreakdown: "list.number"
        case .needsMP4: "cpu"
        case .notScanned: "magnifyingglass"
        case .noMetadata: "globe"
        case .notOrganized: "sparkles"
        }
    }

    /// What to do about it, in one line.
    var advice: String {
        switch self {
        case .noBreakdown: "Rip names come from it — Find Metadata › IAFD"
        case .needsMP4: "Masters are waiting on the encoder"
        case .notScanned: "Scan Disc reads its titles and chapters"
        case .noMetadata: "Find Metadata"
        case .notOrganized: "Organize DVD sorts it into the layout"
        }
    }
}

struct AppNotice: Identifiable {
    let kind: NoticeKind
    let folder: URL
    let projectTitle: String
    var id: String { "\(kind.rawValue)|\(folder.path)" }
}

enum NoticeBuilder {
    /// Every open condition in the library, most actionable first.
    ///
    /// Pure and in-memory: no file reads, so the bell can be opened as often as
    /// anyone likes. A project raises AT MOST ONE notice — its earliest unmet
    /// step — because a folder that has had nothing done to it would otherwise
    /// fill the panel with five rows that all mean "start here".
    static func needsAttention(_ projects: [DVDProject]) -> [AppNotice] {
        projects.compactMap { project -> AppNotice? in
            guard let kind = firstProblem(project) else { return nil }
            return AppNotice(kind: kind, folder: project.folderURL, projectTitle: project.title)
        }
        .sorted {
            $0.kind.rank != $1.kind.rank
                ? $0.kind.rank < $1.kind.rank
                : $0.projectTitle.localizedStandardCompare($1.projectTitle) == .orderedAscending
        }
    }

    /// The earliest step this project hasn't finished — in the order the work
    /// actually happens, so the row names something that can be done NOW.
    ///
    /// Only projects that have been STARTED can raise one. Measured against
    /// the real library, judging every project against every step made the
    /// bell say 301 of 301 — including 203 folders nobody has touched yet.
    /// That is not a list of problems, it is the library. A badge that is
    /// always maxed out is a badge nobody reads, so the bell answers the
    /// narrower and far more useful question: what did I START and not finish?
    private static func firstProblem(_ project: DVDProject) -> NoticeKind? {
        guard started(project) else { return nil }
        // A ripped-only folder with no disc can't be scanned and doesn't need
        // organizing; judging it by steps it can never take is just noise.
        let hasDisc = project.hasSource
        if !project.isOrganized && hasDisc { return .notOrganized }
        if project.metadataMD == nil { return .noMetadata }
        if hasDisc && project.knownScans.isEmpty { return .notScanned }
        if !project.hasBreakdown { return .noBreakdown }
        if project.awaitingExport { return .needsMP4 }
        return nil
    }

    /// Has anyone done anything to this project? Any of the app's own marks —
    /// the layout, a metadata file, a scan, or something ripped — means the
    /// work is underway and its gaps are worth naming.
    private static func started(_ project: DVDProject) -> Bool {
        project.isOrganized
            || project.metadataMD != nil
            || !project.sceneFiles.isEmpty
            || !project.knownScans.isEmpty
    }

    /// Recently touched projects, newest first.
    ///
    /// From the FOLDER's modification date, not an event log: the folder date
    /// moves whenever anything is written into it, so it already answers "what
    /// have I been working on" without reading 300 eventlog.txt files over SMB
    /// to find out.
    static func recent(_ projects: [DVDProject], limit: Int = 25) -> [DVDProject] {
        projects
            .filter { $0.dateModified != nil }
            .sorted { ($0.dateModified ?? .distantPast) > ($1.dateModified ?? .distantPast) }
            .prefix(limit)
            .map { $0 }
    }
}

#if DEBUG
extension NoticeBuilder {
    static let selfTest: Void = {
        func project(_ name: String, organized: Bool = true, metadata: Bool = true,
                     breakdown: Bool = true, source: Bool = true) -> DVDProject {
            let p = DVDProject(folderURL: URL(fileURLWithPath: "/library/\(name)", isDirectory: true))
            p.title = name
            p.isOrganized = organized
            p.metadataMD = metadata ? URL(fileURLWithPath: "/library/\(name)/metadata.md") : nil
            p.hasBreakdown = breakdown
            if source { p.source = DVDSource(kind: .iso, url: URL(fileURLWithPath: "/library/\(name)/x.iso")) }
            return p
        }

        // Untouched folders are the LIBRARY, not a problem list. Measured:
        // judging every project against every step made this say 301 of 301.
        let untouched = project("Untouched", organized: false, metadata: false, breakdown: false)
        assert(firstProblem(untouched) == nil, "nobody has started this one")

        // One notice per project, and it names the EARLIEST unmet step: a
        // started folder missing the layout says "organize", not five things.
        let raw = project("Raw", organized: false, metadata: false, breakdown: false)
        raw.sceneFiles = [URL(fileURLWithPath: "/library/Raw/Scenes/a.mkv")]
        assert(firstProblem(raw) == .notOrganized)

        // A ripped-only folder has no disc — it can't be scanned or organized,
        // so it must not be nagged about either.
        let rippedOnly = project("Ripped Only", organized: false, metadata: true,
                                 breakdown: true, source: false)
        assert(firstProblem(rippedOnly) == nil)

        // Scanned, metadata present, breakdown missing — the one that matters.
        let noBreakdown = project("No Breakdown", breakdown: false)
        noBreakdown.scan = HandBrakeScanResult(titles: [], mainFeature: 1)
        assert(firstProblem(noBreakdown) == .noBreakdown)

        // Everything done: silence. A panel that always has rows is ignored.
        let done = project("Done")
        done.scan = HandBrakeScanResult(titles: [], mainFeature: 1)
        assert(firstProblem(done) == nil)

        // Ordering puts the breakdown ahead of an encode backlog.
        let notices = needsAttention([done, noBreakdown, raw])
        assert(notices.count == 2)
        assert(notices.first?.kind == .noBreakdown)
    }()
}
#endif
