import Foundation
import Observation
import AppKit
import UniformTypeIdentifiers
import UserNotifications

struct DependencyStatus {
    let name: String
    let isInstalled: Bool
    let path: String?
    let version: String?
}

/// What is highlighted in the sidebar: a library project or a queued job.
enum SidebarItem: Hashable {
    case project(UUID)
    case job(UUID)
}

@Observable
final class ConversionViewModel {
    // MARK: - Observable State

    var jobs: [ConversionJob] = []
    var logEntries: [LogEntry] = []
    var isProcessing = false
    var showActivityLog = true
    var selectedJob: ConversionJob?
    var dependencies: [DependencyStatus] = []
    var hasCheckedDependencies = false

    /// Active scene marker editor session. When set, ContentView shows the editor
    /// instead of the job list. Set to nil to close the editor.
    var activeMarkerSession: SceneMarkerSession?

    // MARK: - Library (project browser)

    var projects: [DVDProject] = []
    var isLoadingLibrary = false
    var sidebarSelection: SidebarItem? {
        didSet { handleSelectionChange(from: oldValue) }
    }

    /// What is highlighted in the sidebar, which is not the same question as
    /// what the detail pane is showing.
    ///
    /// The List binds here so shift- and cmd-click work; `sidebarSelection`
    /// stays the single item being VIEWED and is derived from this whenever
    /// exactly one thing is picked. Keeping them separate is deliberate — a
    /// dozen places set `sidebarSelection` to navigate somewhere, and none of
    /// them mean "replace the user's multi-selection".
    var sidebarMultiSelection: Set<SidebarItem> = [] {
        didSet {
            guard sidebarMultiSelection.count == 1,
                  let only = sidebarMultiSelection.first,
                  only != sidebarSelection else { return }
            sidebarSelection = only
        }
    }

    /// The projects a batch action should act on: everything highlighted, or
    /// the single viewed project when nothing is multi-selected.
    func selectedProjects() -> [DVDProject] {
        let ids = sidebarMultiSelection.compactMap { item -> UUID? in
            if case .project(let id) = item { return id }
            return nil
        }
        if ids.count > 1 {
            let wanted = Set(ids)
            return projects.filter { wanted.contains($0.id) }
        }
        if case .project(let id) = sidebarSelection,
           let one = projects.first(where: { $0.id == id }) {
            return [one]
        }
        return []
    }

    /// Per-project right-panel memory: what was open (a file preview or the
    /// Scene Ripper on a title) when the user last left the project. Makes
    /// bouncing between projects for comparisons free.
    enum ProjectViewState {
        case preview(URL)
        case chapterRip(titleIndex: Int)
    }
    private var lastProjectView: [URL: ProjectViewState] = [:]

    /// Bumped whenever performer headshots land so avatar rows re-render.
    var headshotsVersion = 0
    private var headshotBackfillAttempted: Set<URL> = []

    /// Projects imported before headshot capture existed have no pictures —
    /// on first view this session, quietly re-fetch their IAFD page and pull
    /// any missing castbox headshots into the shared database.
    func backfillPerformerPics(for project: DVDProject) {
        guard !headshotBackfillAttempted.contains(project.folderURL) else { return }
        headshotBackfillAttempted.insert(project.folderURL)
        // Every bail below SAYS SO. This used to return silently in four
        // places, so "why are there no faces?" had no answer anywhere — a disc
        // whose metadata.md came from AdultEmpire has no IAFD section, so
        // `sourceURL` is nil and this gave up without a word, looking
        // identical to a download that failed and to one that never ran.
        // Same rule as skipped titles: say what was skipped and why.
        guard let meta = ProjectMetadataService.read(projectFolder: project.folderURL) else {
            log("Performer pics: \(project.title) has no metadata.md yet — Find Metadata first")
            return
        }
        guard let urlString = meta.sourceURL, let url = URL(string: urlString) else {
            log("Performer pics: \(project.title) has no IAFD page — faces come from IAFD's "
                + "cast box, and this metadata.md was written from another source. "
                + "Find Metadata → IAFD to add one.")
            return
        }
        // Trigger on the WHOLE credited cast, not just the women. The fetch
        // below saves everyone's picture, so gating on the female half meant a
        // project whose women were all covered never went back for the rest.
        let names = meta.allPerformers.map(\.name) + project.performers
        guard names.contains(where: { PerformerStore.shared.headshotURL(for: $0) == nil }) else {
            log("Performer pics: all \(Set(names.map { $0.lowercased() }).count) name(s) on "
                + "\(project.title) already have one")
            return
        }
        Task { [weak self] in
            let fresh: MovieMetadata?
            do {
                fresh = try await MetadataFetcher().fetchMetadata(from: url)
            } catch {
                // Most often the scraper session hitting a Cloudflare
                // challenge, which is fixable — but only if it is said.
                await MainActor.run {
                    self?.log("Performer pics: couldn't read \(url.host ?? "the source page") "
                              + "for \(project.title) — \(error.localizedDescription)")
                }
                return
            }
            guard let fresh else { return }
            let pics = await PerformerStore.shared.fetchHeadshots(for: fresh.allPerformers)
            await MainActor.run {
                if pics > 0 {
                    self?.headshotsVersion += 1
                    self?.log("Performer pics: \(pics) downloaded for \(project.title)")
                } else {
                    self?.log("Performer pics: the page for \(project.title) offered none "
                              + "we don't already have")
                }
            }
        }
    }

    /// Bumped whenever a scene record is written.
    ///
    /// `SceneStore` is a plain enum with a static cache — nothing about it is
    /// observable, so a view that read `SceneStore.favourites(...)` in its body
    /// never re-rendered when one changed. The scene card's heart saved
    /// perfectly and then sat there unfilled, which reads as a dead button and
    /// is the same shape as the four bugs in CLAUDE.md: written, never read.
    var sceneRecordsVersion = 0

    /// Save a scene record and tell the views. Every heart, kind and note goes
    /// through here rather than calling `SceneStore.save` directly, because the
    /// repaint is not optional and remembering it at each call site is how it
    /// went missing in the first place.
    func saveScene(_ record: SceneRecord, project: URL) {
        SceneStore.save(record, project: project)
        sceneRecordsVersion &+= 1
    }

    /// The performer whose scraped page is on screen.
    var activePerformerPage: IAFDPerson?

    /// Read everything IAFD holds on one person.
    ///
    /// Their own page, not the movie pages that mention them: aliases, the
    /// dates, the measurements and the whole filmography live only there. The
    /// picture is pulled in the same pass, because a performer with no face is
    /// the most common gap in the database and this page always has one.
    func scrapePerformer(_ name: String, from url: URL) {
        Task { [weak self] in
            do {
                let person = try await IAFDPersonScraper.fetch(url)
                if let src = person.headshot,
                   PerformerStore.shared.headshotURL(for: name) == nil,
                   let picture = URL(string: src),
                   let (data, _) = try? await URLSession.shared.data(from: picture),
                   data.count > 1000 {
                    PerformerStore.shared.noteHeadshot(name: name, data: data)
                }
                await MainActor.run {
                    self?.headshotsVersion &+= 1
                    self?.activePerformerPage = person
                    self?.log("\(person.name): \(person.facts.count) facts, "
                              + "\(person.credits.count) credits from IAFD")
                }
            } catch {
                await MainActor.run {
                    self?.log("Could not read \(name)'s IAFD page: "
                              + error.localizedDescription, level: .warning)
                }
            }
        }
    }

    /// Go back for pictures on demand, ignoring "already tried this session".
    ///
    /// The automatic pass runs once per project per launch and gives up when
    /// every credited name already has a face. Asking by hand means the answer
    /// changed — a name was re-gendered, a page was re-scraped — so the guard
    /// that makes the automatic version cheap is exactly what has to go.
    func refreshPerformerPics(for project: DVDProject) {
        headshotBackfillAttempted.remove(project.folderURL)
        backfillPerformerPics(for: project)
    }

    /// Sidebar search text — lives here (not view @State) so the detail
    /// page's tag pills can drive the library filter.
    var librarySearch = ""

    /// The DVD picker owns choosing a title now: it opens on launch and on
    /// ⌘1, and the sidebar stays out of the way.
    var showDVDPicker = false

    /// Filter + sort the library the same way everywhere — the picker and
    /// the (currently hidden) sidebar must never disagree about what
    /// "Organized" or "60fps" matches.
    func libraryProjects(filter: LibraryFilter, sort: LibrarySort) -> [DVDProject] {
        let base: [DVDProject] = switch filter {
        case .all: projects
        case .organized: projects.filter(\.isOrganized)
        case .unorganized: projects.filter { !$0.isOrganized }
        }
        let terms = librarySearch.lowercased().split(separator: " ").map(String.init)
        // fps/scan/source terms match their class exactly; everything else is
        // substring search over the blob.
        let matched = terms.isEmpty ? base
            : base.filter { p in terms.allSatisfy { p.matches(term: $0) } }
        switch sort {
        case .name:
            return matched
        case .dateAdded:
            return matched.sorted { ($0.dateAdded ?? .distantPast) > ($1.dateAdded ?? .distantPast) }
        case .dateModified:
            return matched.sorted { ($0.dateModified ?? .distantPast) > ($1.dateModified ?? .distantPast) }
        }
    }

    /// Full-viewport image viewer. Lives on the ViewModel so the overlay can
    /// be drawn by ContentView (whole window) while any pane triggers it.
    var lightboxImages: [URL] = []
    var lightboxIndex = 0

    func openLightbox(_ images: [URL], at url: URL) {
        guard !images.isEmpty else { return }
        lightboxImages = images
        lightboxIndex = images.firstIndex(of: url) ?? 0
    }

    /// Wraps around at both ends — paging past the last returns to the first.
    func stepLightbox(_ delta: Int) {
        guard !lightboxImages.isEmpty else { return }
        let count = lightboxImages.count
        lightboxIndex = ((lightboxIndex + delta) % count + count) % count
    }

    /// One idet pixel probe per project, kicked off on first view — the
    /// disc header's progressive/interlaced flag lies, this is the real
    /// 60fps answer. Cached in the library cache forever after.
    private var cadenceProbesInFlight: Set<URL> = []
    func verifyFieldCadence(for project: DVDProject) {
        // Already measured in a past session: the cache has it, metadata.md
        // may not (probes predate that line). Cheap — the writer skips the
        // file entirely when the section already says this.
        if let known = project.fieldCadence {
            // Once per project per session, off the main thread: this is
            // called from the header's onAppear and it touches the NAS.
            guard cadenceProbesInFlight.insert(project.folderURL).inserted else { return }
            let folder = project.folderURL, detail = project.fieldCadenceDetail
            Task.detached(priority: .utility) { [weak self] in
                let saved = ProjectMetadataService.saveDiscSummary(
                    cadence: known, cadenceDetail: detail, projectFolder: folder)
                // A dropped write used to vanish without trace: the result was
                // discarded, and the in-flight guard below blocks a retry for
                // the rest of the session. Releasing the guard on failure lets
                // the next view try again — by then metadata.md usually exists.
                if !saved {
                    await MainActor.run { self?.cadenceProbesInFlight.remove(folder) }
                }
            }
            return
        }
        guard let source = project.source?.url,
              !cadenceProbesInFlight.contains(project.folderURL) else { return }
        cadenceProbesInFlight.insert(project.folderURL)
        Task { @MainActor [weak self] in
            do {
                let result = try await ChapterThumbnailService.probeFieldCadence(source: source)
                guard let self else { return }
                project.fieldCadence = result.cadence.rawValue
                project.fieldCadenceDetail = result.detail
                let label = switch result.cadence {
                case .interlaced: "60fps — true interlaced video"
                case .telecine: "30fps — telecined film (24p content)"
                case .progressive: "30fps — true progressive"
                }
                self.log("Field cadence: \(project.title) → \(label) (\(result.detail))")
                self.persistLibraryCache(containing: project)
                // Onto the NAS beside the files: the cache is local, and a
                // transcoder on another machine has no other way to learn the
                // measured answer.
                // Same trap as the cached path above: on a folder organized
                // moments ago this fires before metadata.md exists. Say so,
                // and leave the guard open so a later view writes it.
                if !ProjectMetadataService.saveDiscSummary(cadence: result.cadence.rawValue,
                                                          cadenceDetail: result.detail,
                                                          projectFolder: project.folderURL) {
                    self.log("Cadence not written to metadata.md yet for \(project.title) — "
                             + "no file to write into; the next scan carries it in",
                             level: .warning)
                    self.cadenceProbesInFlight.remove(project.folderURL)
                }
            } catch {
                self?.log("Field cadence probe failed for \(project.title): \(error.localizedDescription)",
                          level: .warning)
            }
            self?.cadenceProbesInFlight.remove(project.folderURL)
        }
    }

    /// Save the library cache for whichever root holds this project.
    private func persistLibraryCache(containing project: DVDProject) {
        guard let root = settings.libraryRoots.first(where: { project.folderURL.path.hasPrefix($0.path) })
        else { return }
        let rootProjects = projects.filter { $0.folderURL.path.hasPrefix(root.path) }
        Task.detached(priority: .utility) { [libraryScanner] in
            libraryScanner.saveCache(root: root, projects: rootProjects)
        }
    }

    /// Projects whose artwork is being re-fetched right now, so the badge on
    /// the poster can spin and can't be pressed twice into two lookups.
    var coverRefreshing: Set<URL> = []

    /// The poster's update badge: ask Adult DVD Marketplace for this release's
    /// artwork again.
    ///
    /// Deliberately the SAME headless lookup Organize runs rather than a
    /// second art-only fetcher — the import already downloads the covers,
    /// stages them beside the existing ones and hands them to the confirm
    /// sheet, and a parallel path would be a second set of rules for which
    /// cover wins.
    @MainActor
    func refreshCoverArt(for project: DVDProject) {
        let folder = project.folderURL
        guard !coverRefreshing.contains(folder) else { return }
        coverRefreshing.insert(folder)
        Task { @MainActor in
            log("Cover: asking Adult DVD Marketplace for \(project.title)'s artwork…")
            let miss = await autoFetchMarketplace(for: project)
            coverRefreshing.remove(folder)
            if let miss {
                log("Cover: \(miss)", level: .warning)
            } else {
                logProjectEvent(folder, "Re-fetched cover art from Adult DVD Marketplace")
            }
            refreshProject(projects.first { $0.folderURL == folder } ?? project)
        }
    }

    /// Right-clicked image → canonical cover art. Copies the file to
    /// cover-front/back.<ext> at the project root (replacing any existing
    /// canonical cover — that's the point of the click) and rescans.
    func useAsCover(_ file: URL, front: Bool, for project: DVDProject) {
        let canonical = front ? "cover-front" : "cover-back"
        do {
            // Clear other-extension canonicals too, so the scanner can't
            // pick a stale cover-front.png over the new cover-front.jpg.
            for ext in ["jpg", "jpeg", "png", "webp"] {
                let old = project.folderURL.appendingPathComponent("\(canonical).\(ext)")
                if old != file, FileManager.default.fileExists(atPath: old.path) {
                    try FileManager.default.removeItem(at: old)
                }
            }
            let dest = project.folderURL.appendingPathComponent("\(canonical).\(file.pathExtension.lowercased())")
            if dest != file {
                try FileManager.default.copyItem(at: file, to: dest)
            }
            AppleDouble.strip(dest)
            // The copy, not the original the user right-clicked: their file
            // stays exactly as it was, and only the canonical cover this app
            // owns gets re-encoded.
            let saving = ImageOptimizer.optimize(at: dest)
            log("Cover: \(file.lastPathComponent) → \(dest.lastPathComponent) for \(project.title)"
                + (saving.map { " (\($0.text))" } ?? ""))
            logProjectEvent(project.folderURL, "Set \(canonical) from \(file.lastPathComponent)")
            refreshProject(project)
        } catch {
            log("Set cover failed: \(error.localizedDescription)", level: .error)
        }
    }

    /// How many leading chapters makemkvcon left out of the MKV.
    ///
    /// The picker numbers chapters the way the HandBrake scan does; the rip
    /// is numbered the way makemkvcon wrote it, and the two disagree when
    /// makemkvcon drops cells — on Dunes it skipped the 30 s intro, the 2:49
    /// black opening and two sub-second transition cells, so MKV chapter 1
    /// WAS scan chapter 5 and every cut landed a scene and a half late.
    ///
    /// The durations line the lists back up: slide the MKV's durations along
    /// the scan's and take the shift that fits best. A bad fit (nothing
    /// matches within a second per chapter) means the lists aren't a simple
    /// subsequence, so it reports 0 and cutting stays positional.
    static func chapterShift(scan: [Double], mkv: [Double]) -> Int {
        guard !mkv.isEmpty, scan.count > mkv.count else { return 0 }
        var best = (shift: 0, error: Double.infinity)
        for shift in 0...(scan.count - mkv.count) {
            var error = 0.0
            for i in 0..<mkv.count { error += abs(scan[i + shift] - mkv[i]) }
            if error < best.error { best = (shift, error) }
        }
        return best.error / Double(mkv.count) <= 1.0 ? best.shift : 0
    }

    #if DEBUG
    /// Pinned to the measured Dunes rip: 15 scanned chapters, 11 in the MKV,
    /// makemkvcon having dropped the first four.
    static let chapterShiftSelfTest: Void = {
        let scan = [30.3, 169.4, 0.4, 4.3, 1072.9, 48.5, 950.7, 28.6, 928.2,
                    20.4, 1067.7, 44.2, 932.5, 42.0, 97.5]
        assert(chapterShift(scan: scan, mkv: Array(scan[4...])) == 4)
        // Same count → nothing to align.
        assert(chapterShift(scan: scan, mkv: scan) == 0)
        // Dropped from the END instead: the head still matches, shift 0.
        assert(chapterShift(scan: scan, mkv: Array(scan[0..<11])) == 0)
        // Durations that match nothing: refuse to guess.
        assert(chapterShift(scan: scan, mkv: [500.0, 600.0, 700.0]) == 0)
    }()
    #endif

    /// What "Tidy Folder" would remove: macOS's "._" sidecars and .DS_Store,
    /// plus thumbnails that sit beside a video (they live in the local cache
    /// now). Counted first so the button can say what it will do — nothing on
    /// the NAS gets deleted without the number being on screen.
    func clutter(in dir: URL) -> (sidecars: [URL], thumbs: [URL]) {
        let videos = FileTreeView.children(of: dir)
            .filter { FileRowView.videoExtensions.contains($0.pathExtension.lowercased()) }
        let thumbs = videos.compactMap { SceneThumbs.legacySibling(for: $0) }
        return (AppleDouble.clutter(in: dir), thumbs)
    }

    /// How many junk files are under this project — answered from a cache,
    /// because the question is asked from a view body.
    ///
    /// This walks the whole project tree, which on this NAS is seconds. It was
    /// briefly called straight from `rootFilesSection`'s body, so every single
    /// redraw of the DVD page did a recursive SMB walk ON THE MAIN THREAD and
    /// the window stopped responding. Nothing in a `body` may block; the body
    /// reads the number, and the walk happens once, off the main actor.
    private var clutterCounts: [URL: Int] = [:]
    private var clutterInFlight: Set<URL> = []

    func clutterCount(of project: DVDProject) -> Int? {
        clutterCounts[project.folderURL]
    }

    func countClutter(of project: DVDProject) {
        let folder = project.folderURL
        guard clutterCounts[folder] == nil, !clutterInFlight.contains(folder) else { return }
        clutterInFlight.insert(folder)
        Task.detached(priority: .utility) { [weak self] in
            let found = AppleDouble.clutter(under: folder).count
            await MainActor.run {
                self?.clutterCounts[folder] = found
                self?.clutterInFlight.remove(folder)
            }
        }
    }

    /// Junk anywhere under the project. Callers that are not a view body.
    func projectClutter(of project: DVDProject) -> [URL] {
        AppleDouble.clutter(under: project.folderURL)
    }

    /// Delete them, regenerating each thumbnail into the cache first so the
    /// file browser doesn't lose its preview frames.
    func tidyFolder(_ dir: URL, in project: DVDProject) {
        let found = clutter(in: dir)
        // Safe to delete outright: the row decodes its frame from the video.
        for thumb in found.thumbs {
            try? FileManager.default.removeItem(at: thumb)
        }
        for sidecar in found.sidecars {
            try? FileManager.default.removeItem(at: sidecar)
        }
        let removed = found.thumbs.count + found.sidecars.count
        log("Tidy \(dir.lastPathComponent): removed \(found.sidecars.count) sidecar(s) and \(found.thumbs.count) in-folder thumbnail(s)")
        if removed > 0 {
            logProjectEvent(project.folderURL,
                            "Tidied \(dir.lastPathComponent): \(found.sidecars.count) ._ file(s), \(found.thumbs.count) thumbnail(s)")
            refreshProject(project)
        }
    }

    // MARK: - Cover replacement (staged, confirmed)

    /// A downloaded cover waiting for a yes/no, with the one it would replace.
    struct CoverChange: Identifiable {
        let id = UUID()
        let project: DVDProject
        let sides: [Side]

        struct Side: Identifiable {
            var id: String { stem }
            let stem: String        // cover-front / cover-back
            let current: URL
            let incoming: URL
        }

        /// Cover files at a project root, staged downloads included — what a
        /// freshly-imported project might need trimming.
        static func coverFiles(in folder: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? [])
                .filter { ["jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }
                .filter { $0.lastPathComponent.lowercased().hasPrefix("cover-") }
        }

        /// nil when the import replaced nothing (no existing cover, or the
        /// page had no art) — there's nothing to ask about.
        init?(project: DVDProject) {
            let fm = FileManager.default
            let files = (try? fm.contentsOfDirectory(at: project.folderURL,
                                                     includingPropertiesForKeys: nil)) ?? []
            var sides: [Side] = []
            for stem in ["cover-front", "cover-back"] {
                guard let incoming = files.first(where: {
                    $0.lastPathComponent.hasPrefix("\(stem).incoming.")
                }) else { continue }
                let current = files.first {
                    let name = $0.deletingPathExtension().lastPathComponent
                    return name == stem
                }
                guard let current else {
                    // Nothing to compare against: just take it.
                    try? fm.moveItem(at: incoming,
                                     to: project.folderURL.appendingPathComponent(
                                        stem + "." + incoming.pathExtension))
                    continue
                }
                sides.append(Side(stem: stem, current: current, incoming: incoming))
            }
            guard !sides.isEmpty else { return nil }
            self.project = project
            self.sides = sides
        }
    }

    var pendingCoverChange: CoverChange?

    /// Yes: the staged file takes the canonical name. No: it's deleted.
    func resolveCoverChange(_ change: CoverChange, accept: Bool) {
        let fm = FileManager.default
        for side in change.sides {
            if accept {
                try? fm.removeItem(at: side.current)
                try? fm.moveItem(at: side.incoming,
                                 to: change.project.folderURL.appendingPathComponent(
                                    side.stem + "." + side.incoming.pathExtension))
            } else {
                try? fm.removeItem(at: side.incoming)
            }
        }
        log(accept ? "Covers replaced for \(change.project.title)"
                   : "Kept the existing covers for \(change.project.title)")
        pendingCoverChange = nil
        CoverThumbs.invalidate(change.project.galleryImages)
        refreshProject(change.project)
    }

    /// Delete a file that's about to be replaced, saying so when it can't be.
    ///
    /// These sites used `try?`, which hid the only useful information: when the
    /// old file is locked (Finder preview, antivirus, another process), removal
    /// fails silently and the moveItem that follows throws a bare "file exists"
    /// — an error that describes the symptom and never the cause.
    private func clearForReplacement(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            log("Could not replace \(url.lastPathComponent) — \(error.localizedDescription)",
                level: .warning)
        }
    }

    // MARK: - Drag and drop

    /// Video files accepted by the scene editor.
    static let droppableVideoExtensions: Set<String> = ["mkv", "mp4", "avi", "mpg", "vob"]

    /// Route dropped files: video → scene editor, title folder → organize,
    /// ISO or VIDEO_TS → rip.
    ///
    /// One copy, on purpose. ContentView and DropZoneView each carried a
    /// byte-identical version of this and CLAUDE.md asked whoever touched one to
    /// remember the other — which is a bug waiting for the first person who
    /// doesn't. Adding a format in one place now changes both drop targets.
    func handleDrop(providers: [NSItemProvider]) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }

                let ext = url.pathExtension.lowercased()
                let isISO = ext == "iso"
                let isVideo = Self.droppableVideoExtensions.contains(ext)
                let isDirectory = url.hasDirectoryPath

                guard isISO || isVideo || isDirectory else { return }

                Task { @MainActor in
                    if isVideo {
                        self.openSceneEditor(url: url)
                    } else if isDirectory && url.lastPathComponent.uppercased() != "VIDEO_TS" {
                        // A title folder → organize its layout (Source/Scenes/
                        // Screens, covers at root). VIDEO_TS folders still rip.
                        self.organizeFolder(url)
                    } else {
                        self.addJob(from: url)
                    }
                }
            }
        }
    }

    // MARK: - MP4 encoding

    /// Queue an MP4 encode for every master still missing one.
    ///
    /// The encode runs here, on this Mac, through the same HandBrake preset the
    /// disc rips use — one ConversionJob per master, so they inherit the queue,
    /// the progress bar, stall detection and cancellation for free.
    func encodeToMP4(_ project: DVDProject, only chosen: [URL]? = nil) {
        let files = chosen ?? MP4EncodeService.pending(in: project.masterFolder,
                                                       finished: project.scenesFolder)
        guard !files.isEmpty else {
            log("MP4: nothing to encode for \(project.title) — every master already has one")
            return
        }
        try? FileManager.default.createDirectory(at: project.scenesFolder,
                                                 withIntermediateDirectories: true)
        for file in files {
            var job = ConversionJob(sourceURL: file)
            job.mp4Spec = .init(
                input: file,
                output: MP4EncodeService.destination(for: file,
                                                     finished: project.scenesFolder),
                projectFolder: project.folderURL,
                label: file.deletingPathExtension().lastPathComponent)
            jobs.append(job)
        }
        log("MP4: queued \(files.count) encode(s) for \(project.title)")
        logProjectEvent(project.folderURL, "Queued \(files.count) scene(s) for MP4 encoding")
        processQueue()
    }

    /// Crop scanner white off one image, by hand.
    func trimCover(_ url: URL) {
        #if DEBUG
        _ = CoverArt.selfTest
        #endif
        guard let trim = CoverArt.trimWhiteBorder(at: url) else {
            log("Cover: \(url.lastPathComponent) has no white border worth trimming")
            return
        }
        log("Cover: trimmed \(url.lastPathComponent) — \(trim)")
        CoverThumbs.invalidate([url])
        CoverVersion.shared.value += 1
        if let project = projects.first(where: { url.path.hasPrefix($0.folderURL.path) }) {
            logProjectEvent(project.folderURL, "Trimmed white border on \(url.lastPathComponent)")
            refreshProject(project)
        }
    }

    /// Decode a title's chapter frames without opening the ripper — the
    /// Detected Scenes cards use them as their thumbnails.
    func generateFrames(for project: DVDProject, title: HandBrakeTitle) {
        guard framesInFlight.insert(project.folderURL).inserted else { return }
        let session = ChapterRipSession(project: project, title: title)
        loadCachedChapterFrames(for: session)
        if session.thumbsState != .ready {
            generateChapterFrames(for: session)
        }
    }

    private var framesInFlight: Set<URL> = []

    // MARK: - Project warm-up (the skeleton)

    /// Projects whose folder reads are already in memory. A project not in
    /// here renders as a skeleton — every read the page needs is an SMB round
    /// trip, and doing them while the body evaluates is what made the click
    /// feel slow. The set never shrinks: once warm, always warm for the
    /// session, and the caches invalidate themselves on any write.
    var warmProjects: Set<URL> = []

    /// Pull everything the DVD page reads into memory, off the main thread,
    /// then let it draw.
    func warmUp(_ project: DVDProject) {
        let folder = project.folderURL
        guard !warmProjects.contains(folder) else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            // Bring any scene boundaries still in the old Application Support
            // blob into the project folder, once, without the user asking.
            let moved = RipChoicesStore.migrateLegacy(for: folder)
            if moved > 0 {
                await MainActor.run {
                    self?.log("Moved \(moved) saved scene selection(s) into "
                              + "\(folder.lastPathComponent)/rip-choices.json")
                }
            }
            _ = ProjectMetadataService.read(projectFolder: folder)
            // The page's own listings: the project root, then every folder it
            // renders a section for, plus the two the layout cares about.
            var dirs = [folder,
                        folder.appendingPathComponent("Scenes"),
                        folder.appendingPathComponent("Source").appendingPathComponent("MKV")]
            dirs += FileTreeView.children(of: folder).filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
            for dir in dirs where FileManager.default.fileExists(atPath: dir.path) {
                _ = FileTreeView.children(of: dir)
            }
            // The cover decode is the other blocking read on first view.
            if let cover = project.coverFront {
                _ = CoverThumbs.thumbnail(for: cover, maxPixel: ProjectDetailView.coverPixels)
            }
            // Titles this disc already gave up, read back from its own folder.
            // Costs one small file; saves the whole disc pass on a fresh
            // install, a wiped cache, or another machine. The reads happen out
            // here — each one is an SMB round trip and there is one per disc.
            let (sources, known) = await MainActor.run {
                (project.allSources, project.knownScans)
            }
            let stored = DiscScanStore.loadAll(project: folder, sources: sources, known: known)
            await MainActor.run {
                self?.apply(stored, to: project)
                self?.warmProjects.insert(folder)
            }
        }
    }

    /// Move a project into the canonical layout: lossless masters to
    /// Source/MKV, finished MP4s to Scenes/. Nothing is deleted and nothing
    /// is renamed — files only move — so it can be run twice safely and a
    /// half-done folder is still a valid one.
    func restructureProject(_ project: DVDProject) {
        let fm = FileManager.default
        var moved = 0
        func move(_ file: URL, into folder: URL) {
            guard file.deletingLastPathComponent() != folder else { return }
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent(file.lastPathComponent)
            guard !fm.fileExists(atPath: dest.path) else {
                log("Restructure: \(dest.lastPathComponent) already exists — left alone", level: .warning)
                return
            }
            do {
                try fm.moveItem(at: file, to: dest)
                moved += 1
            } catch {
                log("Restructure: \(file.lastPathComponent) — \(error.localizedDescription)", level: .error)
            }
        }

        let scenes = project.scenesFolder
        for file in (try? fm.contentsOfDirectory(at: scenes, includingPropertiesForKeys: nil,
                                                 options: [.skipsHiddenFiles])) ?? [] {
            switch file.pathExtension.lowercased() {
            case "mkv": move(file, into: project.mkvFolder)
            case "jpg", "jpeg", "png": move(file, into: project.screensFolder)
            default: break
            }
        }
        log("Restructure \(project.title): moved \(moved) file(s) into the canonical layout")
        if moved > 0 {
            logProjectEvent(project.folderURL, "Restructured: \(moved) file(s) — masters to Source/MKV")
            refreshProject(project)
        }
    }

    /// Mark (or unmark) a subfolder as this project's scenes folder — the
    /// rips in this library live in "110_natural_10" as often as in "Scenes".
    /// The flag is a hidden file inside the folder, so it survives renames
    /// and moves with the folder.
    func markScenesFolder(_ dir: URL, in project: DVDProject, marked: Bool) {
        guard DVDLibraryScanner.setScenesFolder(dir, marked: marked) else {
            log("Scenes folder: could not write the marker in \(dir.lastPathComponent)", level: .error)
            return
        }
        log("Scenes folder: \(dir.lastPathComponent) \(marked ? "marked" : "unmarked") for \(project.title)")
        logProjectEvent(project.folderURL,
                        "\(marked ? "Marked" : "Unmarked") \(dir.lastPathComponent) as the scenes folder")
        refreshProject(project)
    }

    // MARK: - Scene renaming (match exported files to the IAFD breakdown)

    /// Non-empty while the rename preview sheet is up.
    var sceneRenamePlans: [SceneRenamePlan] = []
    var sceneRenameBusy = false

    /// Build old→new names for a project's exported scene files by matching
    /// the "Scene N" in each filename to the IAFD scene breakdown. Files with
    /// no scene number (BTS, trailers) are left alone.
    func planSceneRenames(for project: DVDProject) {
        #if DEBUG
        _ = SceneRename.selfTest
        #endif
        guard let meta = ProjectMetadataService.read(projectFolder: project.folderURL),
              !meta.scenes.isEmpty else {
            log("Rename scenes: no IAFD scene breakdown in metadata.md — run Find Metadata first",
                level: .warning)
            return
        }
        guard !project.sceneFiles.isEmpty else {
            log("Rename scenes: no exported scene files found", level: .warning)
            return
        }
        sceneRenameBusy = true
        Task { @MainActor in
            defer { sceneRenameBusy = false }
            let ffmpeg = try? FFmpegService()
            var plans: [SceneRenamePlan] = []
            for file in project.sceneFiles {
                guard let number = SceneRename.sceneNumber(from: file.lastPathComponent),
                      let scene = meta.scenes.first(where: { $0.number == number }) else { continue }
                // Height only. fps used to go in here from the container's
                // frame rate, and that number is a lie on exactly the discs
                // that matter: an interlaced DVD reports 29.97 because that is
                // its FRAME rate, while the content is 60 fields/sec and bobs
                // to 59.94 on playback. So real 60fps material was being
                // stamped "30fps" in its own filename. The measured verdict
                // lives in metadata.md's Cadence line and on the library pill,
                // where it can be corrected; a filename cannot.
                var suffix = ""
                if let probe = try? await ffmpeg?.probe(file: file),
                   let video = probe.streams?.first(where: { $0.codecType == "video" }),
                   let height = video.height {
                    suffix = ", \(height)p"
                }
                let newName = SceneRename.newName(title: meta.title, year: meta.year,
                                                  performer: scene.femalePerformer, scene: number,
                                                  suffix: suffix,
                                                  ext: file.pathExtension)
                guard newName != file.lastPathComponent else { continue }
                plans.append(SceneRenamePlan(url: file, sceneNumber: number,
                                             performer: scene.femalePerformer, newName: newName))
            }
            guard !plans.isEmpty else {
                log("Rename scenes: nothing to rename — no filename carries a matching \"Scene N\"",
                    level: .warning)
                return
            }
            sceneRenamePlans = plans.sorted { $0.sceneNumber < $1.sceneNumber }
        }
    }

    /// Apply the checked renames. An existing destination is never clobbered.
    func applySceneRenames(_ plans: [SceneRenamePlan], for project: DVDProject) {
        var renamed = 0
        for plan in plans where plan.enabled {
            let dest = plan.url.deletingLastPathComponent().appendingPathComponent(plan.newName)
            guard !FileManager.default.fileExists(atPath: dest.path) else {
                log("Rename skipped — \(plan.newName) already exists", level: .warning)
                continue
            }
            do {
                try FileManager.default.moveItem(at: plan.url, to: dest)
                logProjectEvent(project.folderURL, "Renamed \(plan.currentName) → \(plan.newName)")
                renamed += 1
            } catch {
                log("Rename failed for \(plan.currentName): \(error.localizedDescription)", level: .error)
            }
        }
        log("Renamed \(renamed) scene file(s) in \(project.title)")
        sceneRenamePlans = []
        refreshProject(project)
    }

    /// Chapter-group rip picker sheet. Non-nil while the user is grouping
    /// chapters into scenes for one scanned title.
    var activeChapterSession: ChapterRipSession?

    /// Scene-breakdown editor sheet. Non-nil while somebody is correcting a
    /// project's breakdown by hand.
    var activeBreakdownEditor: DVDProject?

    /// In-app metadata browser sheet. Non-nil while the user is browsing
    /// IAFD/Marketplace for one project's metadata.
    var activeMetadataBrowser: DVDProject?
    /// Which site the browser should open straight into. nil keeps the
    /// pick-a-service screen — that stays the answer when nobody has said.
    var metadataBrowserService: String?

    /// Every site the app can actually IMPORT from, in run order.
    ///
    /// MetadataSite, not ScraperEngine.searchableNames(). The registry answers
    /// "which definitions could search" — a superset — and offering one of
    /// those leads to a page whose "Use This Page" never enables, because
    /// nothing maps its host to a scraper flag. Definitions still do their
    /// real job: MetadataFetcher parses with them, and they resolve hosts.
    var metadataServices: [String] { MetadataSite.allCases.map(\.displayName) }

    /// Take an exact title match without asking.
    ///
    /// Session state, deliberately NOT a setting. It was a stored policy, and
    /// switching it off once to stop a bad AdultEmpire match left every later
    /// lookup waiting for a click — which reads as "organize doesn't find
    /// metadata any more". Automatic is the default every time the browser
    /// opens; turning it off applies to the run in front of you and nothing
    /// after it.
    var metadataAutoMatch = true

    /// This browser session exists to change the COVERS.
    ///
    /// The ordinary import stages new artwork beside the old as
    /// `<stem>.incoming.jpg` and leaves the original in place, because a
    /// metadata lookup is about facts and quietly swapping a cover somebody
    /// chose is the complaint that behaviour exists to answer. Update Artwork
    /// is the opposite: picking a page IS the decision about the cover, so
    /// whatever that page has replaces what is there.
    var metadataBrowserReplacesArtwork = false

    /// A page to open directly, skipping both the chooser AND any search.
    ///
    /// Every place that aims the browser clears whichever of this and
    /// `metadataBrowserService` it is not using — a leftover URL would quietly
    /// hijack the next open, which is the sort of bug that only shows up on
    /// the second use.
    var metadataBrowserURL: URL?

    /// Open a known page in the in-app browser.
    ///
    /// For "Open Source Page" on the scene breakdown, where metadata.md
    /// already records the page it was scraped from. Searching for it again
    /// would be asking a question we have the answer to — and the search is
    /// the part that gets challenged.
    ///
    /// Auto-match is forced OFF: this page IS the match, so leaving it on
    /// would let a look at the source turn into a re-import nobody asked for.
    func openMetadataPage(_ project: DVDProject, at url: URL) {
        metadataBrowserURL = url
        metadataBrowserService = nil
        metadataBrowserReplacesArtwork = false
        metadataAutoMatch = false
        activeMetadataBrowser = project
    }

    /// Open the browser aimed at ONE site, skipping the chooser.
    func findMetadata(_ project: DVDProject, using service: String) {
        metadataBrowserService = service
        metadataBrowserURL = nil
        metadataBrowserReplacesArtwork = false
        metadataAutoMatch = true
        activeMetadataBrowser = project
    }

    /// Projects waiting their turn at the metadata browser.
    ///
    /// A queue rather than N windows: the browser is one WKWebView on one
    /// session, and the sites throttle. One at a time is also the only shape
    /// where "this one matched, that one needs a human" stays readable.
    private var metadataQueue: [DVDProject] = []

    /// Run the metadata step on a selection, one after another.
    func findMetadataForAll(_ projects: [DVDProject]) {
        guard let first = projects.first else { return }
        metadataQueue = Array(projects.dropFirst())
        if !metadataQueue.isEmpty {
            log("Find Metadata: \(projects.count) project(s) queued")
        }
        openMetadataBrowser(first)
    }

    private func openMetadataBrowser(_ project: DVDProject) {
        metadataBrowserService = nil
        metadataBrowserURL = nil
        metadataBrowserReplacesArtwork = false
        metadataAutoMatch = true
        activeMetadataBrowser = project
    }

    /// A lookup finished — hand the window to the next one waiting.
    func metadataBrowserFinished() {
        activeMetadataBrowser = nil
        guard !metadataQueue.isEmpty else { return }
        let next = metadataQueue.removeFirst()
        Task { @MainActor in
            // A beat, or the sheet re-presents before SwiftUI has finished
            // dismissing it and the second one never appears.
            try? await Task.sleep(for: .milliseconds(400))
            self.openMetadataBrowser(next)
        }
    }

    /// Closed by hand — that means stop, not "next please".
    func metadataBrowserCancelled() {
        if !metadataQueue.isEmpty {
            log("Find Metadata: \(metadataQueue.count) remaining cancelled")
            metadataQueue.removeAll()
        }
        metadataBrowserReplacesArtwork = false
        activeMetadataBrowser = nil
    }

    /// Pick a page, take its covers. Opens on the chooser, because which
    /// source has the art you want is the whole question being asked.
    func updateArtwork(for project: DVDProject) {
        metadataBrowserService = nil
        metadataBrowserURL = nil
        metadataBrowserReplacesArtwork = true
        metadataAutoMatch = true
        activeMetadataBrowser = project
    }

    /// Run every site in order without the browser — the same chain Organize
    /// uses, on demand. Release facts first: a Marketplace match hands IAFD
    /// the exact title to search for, which is most of why that lookup lands.
    func scrapeAllMetadata(for project: DVDProject) {
        let folder = project.folderURL
        Task { @MainActor in
            log("Metadata: searching every source for \(project.title)…")
            let marketplace = await autoFetchMarketplace(for: project)
            var refreshed = projects.first { $0.folderURL == folder } ?? project
            await autoFetchAdultEmpire(for: refreshed)
            refreshed = projects.first { $0.folderURL == folder } ?? refreshed
            noteDiscFeatures(of: refreshed)
            let iafd = await autoFetchIAFD(for: refreshed)
            ProjectMetadataService.invalidate(folder)
            noteMetadataGaps(for: folder, marketplace: marketplace, iafd: iafd)
            if marketplace == nil && iafd == nil {
                log("Metadata: both sources matched \(project.title)")
            }
            refreshProject(refreshed)
        }
    }

    /// Where in a DISC the preview should start. Only meaningful when
    /// `previewFile` is an ISO or VIDEO_TS — dvdnav takes a title and chapter
    /// directly, which is the granularity the chapter picker works in.
    /// Cleared with the preview so the next click doesn't inherit them.
    var previewDiscTitle: Int?
    var previewDiscChapter: Int?

    /// File selected in the project browser. While set, the right panel shows
    /// a preview instead of the Activity log.
    var previewFile: URL? {
        didSet {
            // A preview click replaces the Scene Ripper — its choices and
            // frames persist, so bouncing in and out costs nothing.
            if previewFile != nil {
                activeChapterSession = nil
            }
        }
    }

    private func projectURL(of item: SidebarItem?) -> URL? {
        guard case .project(let id) = item else { return nil }
        return projects.first { $0.id == id }?.folderURL
    }

    /// Moving between projects snapshots the outgoing right panel and
    /// restores whatever the incoming project last showed.
    private func handleSelectionChange(from old: SidebarItem?) {
        let oldURL = projectURL(of: old)
        let newURL = projectURL(of: sidebarSelection)
        guard oldURL != newURL else { return }
        if let oldURL {
            if let session = activeChapterSession, session.project.folderURL == oldURL {
                lastProjectView[oldURL] = .chapterRip(titleIndex: session.title.index)
            } else if let preview = previewFile, preview.path.hasPrefix(oldURL.path) {
                lastProjectView[oldURL] = .preview(preview)
            } else {
                lastProjectView[oldURL] = nil
            }
        }
        // Nothing lingers over a different project.
        activeChapterSession = nil
        previewFile = nil
        if let newURL, let saved = lastProjectView[newURL] {
            switch saved {
            case .preview(let url):
                if FileManager.default.fileExists(atPath: url.path) { previewFile = url }
            case .chapterRip(let titleIndex):
                if let project = projects.first(where: { $0.folderURL == newURL }),
                   let title = project.scan?.titles.first(where: { $0.index == titleIndex }) {
                    openChapterPicker(project: project, title: title)
                }
            }
        }
    }

    var selectedProject: DVDProject? {
        guard case .project(let id) = sidebarSelection else { return nil }
        return projects.first { $0.id == id }
    }

    var activeJob: ConversionJob? {
        jobs.first { $0.status == .running }
    }

    var hasCompletedJobs: Bool {
        jobs.contains { $0.status == .completed || $0.status == .failed || $0.status == .cancelled }
    }

    var currentBotState: BotState {
        if let active = activeJob {
            return active.currentStage.botState
        }
        if jobs.contains(where: { $0.status == .failed }) {
            return .error
        }
        return .idle
    }

    var ffmpegReady: Bool {
        dependencies.first(where: { $0.name == "ffmpeg" })?.isInstalled ?? false
    }

    var qtgmcReady: Bool {
        dependencies.contains(where: { $0.name == "vspipe" && $0.isInstalled })
            && dependencies.contains(where: { $0.name == "QTGMC" && $0.isInstalled })
            && dependencies.contains(where: { $0.name == "ffms2" && $0.isInstalled })
            && dependencies.contains(where: { $0.name == "mvtools" && $0.isInstalled })
            && dependencies.contains(where: { $0.name == "nnedi3" && $0.isInstalled })
    }

    // MARK: - Private

    private let settings = AppSettings.shared
    private var currentTask: Task<Void, Never>?
    private var stallTimer: Timer?
    private var lastActivityTime = Date()
    private static let stallTimeout: TimeInterval = 1800 // 30 minutes
    private var logFileHandle: FileHandle?
    // Local, and only local, while it is being written: a log line is emitted
    // from the middle of everything, and none of them should wait on a NAS.
    // `LogArchive` moves finished logs to the library once a minute of silence
    // says nobody is waiting. This used to write into ~/Documents/Dev/… — a
    // path that only existed on one machine and that macOS TCC-protects, so a
    // shipped build would have prompted for Documents access to write a log.
    /// In the vault. It is a local APFS volume, so "never wait on a NAS" still
    /// holds — but a log names every project it touches, which is precisely
    /// what must not sit in Application Support in the clear.
    ///
    /// Computed, not a stored `let`: this used to be evaluated at init, which
    /// is before any vault is open. nil until then, and nothing is lost by it
    /// — `startLogFile` is only ever reached from `ContentView.onAppear`, and
    /// ContentView is not constructed until the vault is unlocked.
    private var logDirectory: URL? { LibraryStore.logs }

    // MARK: - Library Management

    private let libraryScanner = DVDLibraryScanner()

    /// Load every library root — from the per-root scan cache when available
    /// (instant, no NAS walk), with ONE cheap top-level listing per root to
    /// detect added/removed folders; only a detected change or an explicit
    /// rescan walks the whole library again.
    func loadLibrary(forceRescan: Bool = false) {
        let roots = settings.libraryRoots
        guard !roots.isEmpty else { return }
        isLoadingLibrary = true
        ProjectSnapshot.invalidateAll()
        // Roots are real by here, which is the one thing the performer
        // migration needs and cannot check for itself at init time.
        PerformerStore.shared.migrateIfNeeded()
        Task.detached(priority: .userInitiated) { [libraryScanner] in
            let started = Date()
            var all: [DVDProject] = []
            var scannedRoots: [String] = []
            // (root, names the cache was written with) — checked AFTER the UI
            // has the projects.
            var cachedRoots: [(root: URL, names: [String])] = []
            for root in roots {
                _ = root.startAccessingSecurityScopedResource()
                if !forceRescan, let cached = libraryScanner.loadCache(root: root) {
                    all += cached.projects
                    cachedRoots.append((root, cached.topLevelNames))
                    continue
                }
                let found = libraryScanner.scanLibrary(root: root)
                // A scan that comes back EMPTY is a dropped mount far more
                // often than a library somebody emptied. Keep what we already
                // knew and say so, rather than blanking the window and writing
                // the blank down — which is what happened when the NAS
                // reconnected on 2026-08-04 and every launch afterwards opened
                // on nothing.
                if found.isEmpty, let cached = libraryScanner.loadCache(root: root),
                   !cached.projects.isEmpty {
                    self.log("Library: \(root.lastPathComponent) scanned as EMPTY — keeping the "
                             + "\(cached.projects.count) project(s) already known. Check the NAS "
                             + "is mounted, then Rescan.", level: .warning)
                    all += cached.projects
                    cachedRoots.append((root, cached.topLevelNames))
                    continue
                }
                libraryScanner.saveCache(root: root, projects: found)
                scannedRoots.append(root.path)
                all += found
            }
            let projects = all.sorted {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            // Paint FIRST. Everything below this point touches the NAS, and
            // a cold SMB round trip is ~2 s — the library used to sit blank
            // for that long holding projects it had already decoded.
            await MainActor.run {
                self.projects = projects
                self.isLoadingLibrary = false
                var now = self.settings.libraryLastScan
                for path in scannedRoots { now[path] = Date() }
                self.settings.libraryLastScan = now
                let how = forceRescan || !scannedRoots.isEmpty ? "scanned" : "from cache"
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                self.log("Library: \(projects.count) project(s) in \(roots.count) librar\(roots.count == 1 ? "y" : "ies") (\(how), \(ms) ms to screen)")
            }

            // Pool every gendered cast line before anything renders a cast.
            // Whether a name shows must not depend on which project happened to
            // be parsed first.
            PerformerStore.shared.primeGenders(projectFolders: projects.map(\.folderURL))

            // Cached scans are trusted at decode time and verified here: one
            // stat per scanned project, off the critical path. A source whose
            // mtime/size moved loses its stale title list.
            var invalidated = 0
            for project in projects where project.scan != nil {
                guard let source = project.source, let stamp = project.scanStamp else { continue }
                if DVDLibraryScanner.sourceStamp(for: source) != stamp {
                    await MainActor.run { project.scan = nil }
                    invalidated += 1
                }
            }
            if invalidated > 0 {
                await MainActor.run {
                    self.log("\(invalidated) cached disc scan(s) dropped — the source file changed")
                }
            }

            // Did anything appear/disappear at the top level? One listing per
            // library; a change triggers the real rescan.
            let staleRoots = cachedRoots
                .filter { libraryScanner.topLevelNames(root: $0.root) != $0.names }
                .map(\.root)
            if !staleRoots.isEmpty {
                await MainActor.run {
                    self.log("Library changed on disk (\(staleRoots.map(\.lastPathComponent).joined(separator: ", "))) — rescanning…")
                    self.loadLibrary(forceRescan: true)
                }
            }
        }
    }

    /// Add a library root. The new root scans on the next load; existing roots
    /// keep their cache.
    func chooseLibraryRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Add Library"
        panel.message = "Choose a DVD library root (one project folder per title)"
        if panel.runModal() == .OK, let url = panel.url {
            var roots = settings.libraryRoots
            if !roots.contains(url) { roots.append(url) }
            settings.libraryRoots = roots
            loadLibrary()
        }
    }

    func removeLibraryRoot(_ root: URL) {
        settings.libraryRoots = settings.libraryRoots.filter { $0 != root }
        if let cache = DVDLibraryScanner.cacheURL(for: root) {
            try? FileManager.default.removeItem(at: cache)
        }
        loadLibrary()
    }

    /// Re-read one project folder from disk (after a rip or external change),
    /// keeping the session's HandBrake scan cache and selection. The library
    /// cache is updated in the background so the change survives relaunch.
    func refreshProject(_ project: DVDProject) {
        FileTreeView.invalidate(project.folderURL)
        ProjectMetadataService.invalidate(project.folderURL)
        // Anything this project's images were showing may have been rewritten
        // in place (covers especially) — drop them from the thumbnail cache
        // before re-reading, or the pane keeps the old picture.
        CoverThumbs.invalidate(project.galleryImages)
        let fresh = libraryScanner.scanProject(folder: project.folderURL)
        CoverThumbs.invalidate(fresh.galleryImages)
        fresh.scan = project.scan
        // Carry the stamp with the scan, and carry EVERY disc's scan — not just
        // the active one. Rebuilding a project re-reads the FOLDER; it must not
        // discard what was learned from the DISCS. scanSourceAsync refreshes
        // the moment it finishes a multi-disc read, so dropping scansBySource
        // deleted disc 2..N's results microseconds after they were obtained —
        // the log showed both discs scanning, then switching scanned both again.
        fresh.scanStamp = project.scanStamp
        fresh.scansBySource = project.scansBySource
        fresh.collection = project.collection
        fresh.fieldCadence = project.fieldCadence
        fresh.fieldCadenceDetail = project.fieldCadenceDetail
        if let idx = projects.firstIndex(where: { $0.id == project.id }) {
            // Re-selecting the fresh object looks like a PROJECT CHANGE to
            // handleSelectionChange — the old id no longer resolves to a
            // folder, so it clears the right panel. That's what closed the
            // ripper the moment a scan or an organize finished underneath it.
            // A refresh of the same folder is not a project change.
            let session = activeChapterSession
            let preview = previewFile
            projects[idx] = fresh
            sidebarSelection = .project(fresh.id)
            if let session, session.project.folderURL == fresh.folderURL {
                activeChapterSession = session
            } else if let preview, preview.path.hasPrefix(fresh.folderURL.path) {
                previewFile = preview
            }
        }
        if let root = settings.libraryRoots.first(where: { fresh.folderURL.path.hasPrefix($0.path) }) {
            let rootProjects = projects.filter { $0.folderURL.path.hasPrefix(root.path) }
            Task.detached(priority: .utility) { [libraryScanner] in
                libraryScanner.saveCache(root: root, projects: rootProjects)
            }
        }
    }

    /// Rename the project's folder on disk. Everything keys off the folder
    /// name — title guess, metadata search, the organize script — so a typo
    /// is worth fixing at the source. The library entry is rebuilt in place;
    /// the HandBrake scan and the selection survive.
    func renameProject(_ project: DVDProject, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldName = project.folderURL.lastPathComponent
        guard !name.isEmpty, name != oldName else { return }
        guard !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else {
            log("Rename: \"\(name)\" is not a valid folder name", level: .error)
            return
        }
        let dest = project.folderURL.deletingLastPathComponent()
            .appendingPathComponent(name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dest.path) else {
            log("Rename: \"\(name)\" already exists", level: .error)
            return
        }
        do {
            try FileManager.default.moveItem(at: project.folderURL, to: dest)
        } catch {
            log("Rename failed: \(error.localizedDescription)", level: .error)
            return
        }
        // Saved scene boundaries are keyed by folder path — they have to
        // follow the folder or the rename quietly throws away every choice
        // made in the Scene Ripper.
        RipChoicesStore.relocate(from: project.folderURL, to: dest)
        // Anything pointing into the old path is stale now.
        if let preview = previewFile, preview.path.hasPrefix(project.folderURL.path) {
            previewFile = nil
        }
        if activeChapterSession?.project.folderURL == project.folderURL {
            activeChapterSession = nil
        }
        let wasSelected = sidebarSelection == .project(project.id)
        let fresh = libraryScanner.scanProject(folder: dest)
        fresh.scan = project.scan
        // Carry the stamp with the scan, and carry EVERY disc's scan — not just
        // the active one. Rebuilding a project re-reads the FOLDER; it must not
        // discard what was learned from the DISCS. scanSourceAsync refreshes
        // the moment it finishes a multi-disc read, so dropping scansBySource
        // deleted disc 2..N's results microseconds after they were obtained —
        // the log showed both discs scanning, then switching scanned both again.
        fresh.scanStamp = project.scanStamp
        fresh.scansBySource = project.scansBySource
        fresh.collection = project.collection
        fresh.fieldCadence = project.fieldCadence
        fresh.fieldCadenceDetail = project.fieldCadenceDetail
        if let idx = projects.firstIndex(where: { $0.id == project.id }) {
            projects[idx] = fresh
            if wasSelected { sidebarSelection = .project(fresh.id) }
        }
        log("Renamed \"\(oldName)\" → \"\(name)\"")
        logProjectEvent(dest, "Renamed folder from \"\(oldName)\" to \"\(name)\"")
        if let root = settings.libraryRoots.first(where: { dest.path.hasPrefix($0.path) }) {
            let rootProjects = projects.filter { $0.folderURL.path.hasPrefix(root.path) }
            Task.detached(priority: .utility) { [libraryScanner] in
                libraryScanner.saveCache(root: root, projects: rootProjects)
            }
        }
    }

    /// Make one of the folder's other discs the active one. The scan belongs
    /// to whichever disc is active, so it is dropped — the new disc scans on
    /// demand and its own result caches under its own source stamp.
    func switchActiveDisc(to source: DVDSource, in project: DVDProject) {
        guard let current = project.source, current.url != source.url else { return }
        // The membership of this list never changes — the folder holds the
        // discs it holds. Only which one is ACTIVE changes. It used to lift
        // the new disc out and push the old one in at the front, so the rows
        // rotated under the pointer: click the second one and it jumped to the
        // top while the disc you had been reading dropped beneath it.
        var all = project.additionalSources
        all.removeAll { $0.url == source.url }
        if !all.contains(where: { $0.url == current.url }) { all.append(current) }
        project.source = source
        project.additionalSources = all
        activeChapterSession = nil
        log("Active disc: \(source.url.lastPathComponent)")
        // Already read during the last scan — switching is instant instead of
        // another disc pass.
        if let known = project.scansBySource[source.url] {
            project.scan = known
            project.scanStamp = nil
        } else {
            project.scan = nil
            project.scanStamp = nil
            scanSource(of: project)
        }
    }

    /// Lazy HandBrake scan of a project's source. Persisted in the library
    /// cache with the source's mtime+size stamp — revisits skip rescanning
    /// until the source file actually changes.
    func scanSource(of project: DVDProject, force: Bool = false) {
        Task { @MainActor in
            await scanSourceAsync(project, force: force)
        }
    }

    /// Disc reads already running, keyed by FOLDER.
    ///
    /// `project.isScanning` cannot do this job: it lives on the DVDProject
    /// object, and organize's tidy step rebuilds that object mid-pipeline. The
    /// second caller then checked a brand-new instance that said "not
    /// scanning" and started a second HandBrake pass over the same disc —
    /// two reads of one spindle over SMB, finishing slower than either alone.
    /// A folder outlives the object that describes it.
    private var scansInFlight: [URL: Task<Void, Never>] = [:]

    /// Awaitable scan (used directly by the one-button Organize pipeline).
    ///
    /// Whoever asks second WAITS for the read already in flight instead of
    /// starting another — and instead of returning empty-handed, which would
    /// leave Organize with `scan == nil` and silently skip Detect Scenes.
    /// One disc, one read, however many buttons got pressed.
    @MainActor
    func scanSourceAsync(_ project: DVDProject, force: Bool = false) async {
        if let running = scansInFlight[project.folderURL] {
            await running.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performScan(project, force: force)
        }
        scansInFlight[project.folderURL] = task
        await task.value
        scansInFlight[project.folderURL] = nil
    }

    @MainActor
    private func performScan(_ project: DVDProject, force: Bool = false) async {
        guard let source = project.source else { return }
        // Runs on every Scan Disc, including the one that answers from the
        // stored record below — a cached scan says nothing about whether the
        // folder beside the image is a copy of it. Detached so a mount over
        // SMB never delays the titles.
        checkForDuplicateSource(project, force: force)
        // The disc's own record, written beside it. A disc's titles never
        // change, so this is the answer — reading it costs one small file
        // instead of a minute of disc reads. Discs this Mac has already read
        // but never recorded get their record written here.
        if !force {
            let adopted = adoptStoredScans(project)
            if project.scan != nil {
                if adopted {
                    log("Scan: \(project.displayName) was already read — Metadata/, no disc access")
                }
                return
            }
        }
        project.scan = nil
        project.isScanning = true
        project.scanError = nil
        log("Scanning \(project.displayName)...")
        do {
            let handBrake = try HandBrakeService()
            let result = try await handBrake.scan(input: source.url)
            project.scan = result
            project.scansBySource[source.url] = result
            project.isScanning = false
            DiscScanStore.save(result, project: project.folderURL, source: source)
            log("Scan: \(result.titles.count) title(s) in \(project.displayName)")
            logProjectEvent(project.folderURL,
                            "Scanned \(source.kind.badge): \(result.titles.count) title(s), main = title \(result.mainFeature)")
            // EVERY disc in the folder, not just the one being worked on. A
            // multi-disc set left the others unknown until you switched to
            // them one at a time, which is a disc read each and a wait each.
            await scanOtherDiscs(of: project, force: force, handBrake: handBrake)
            preferReadableScan(of: project)
            // No more disc-info.md — the per-title dump went unread. The one
            // line worth keeping (title count, fps, interlaced/progressive)
            // goes into metadata.md's "## Disc" section instead.
            if let summary = HandBrakeService.summaryLine(from: result.discInfo) {
                let main = HandBrakeService.mainTitleVideo(from: result.discInfo)
                // Carry the MEASURED cadence in too, not just the header's
                // claim. The probe runs on first view and writes its own line,
                // but on a fresh folder that happens before metadata.md exists
                // — the write is dropped, and the once-per-session probe guard
                // means it never retries. The file was left asserting the
                // header ("progressive") while the pixels said interlaced.
                // Here the file definitely exists, and saveDiscSummary keeps
                // whatever is already written when passed nil.
                if ProjectMetadataService.saveDiscSummary(summary, mainTitleVideo: main,
                                                          cadence: project.fieldCadence,
                                                          cadenceDetail: project.fieldCadenceDetail,
                                                          projectFolder: project.folderURL) {
                    log("Disc summary → metadata.md: \(summary)")
                } else {
                    // Don't claim a cause that hasn't been checked. "No
                    // metadata.md yet" sends someone to Find Metadata; an
                    // unreadable file is a different problem entirely.
                    let file = project.folderURL.appendingPathComponent("metadata.md")
                    log(FileManager.default.fileExists(atPath: file.path)
                        ? "Disc summary not saved — metadata.md exists but could not be read"
                        : "Disc summary not saved — no metadata.md yet (Find Metadata creates it)",
                        level: .warning)
                }
            }
            // Persist the scan into the library cache.
            refreshProject(project)
        } catch {
            project.scanError = error.localizedDescription
            project.isScanning = false
            log("Scan failed for \(project.displayName): \(error.localizedDescription)", level: .error)
        }
    }

    /// When the active disc's scan is unusable and another copy of the same
    /// disc scans properly, work from the one that scans.
    ///
    /// This library has a folder holding an ISO and a VIDEO_TS that
    /// `SourceDuplicate` proves byte-identical, where HandBrake reads the ISO
    /// as a single 11163 s title with one chapter and the folder as 16 titles
    /// with 41 chapters on the feature. `detectSource` prefers ISOs, so the
    /// PRIMARY scan was the useless one and the Scene Ripper had nothing to
    /// work with — with nothing on screen saying why.
    ///
    /// Only ever switches AWAY from a collapsed scan, so it can't overrule a
    /// deliberate choice: a scan with no chapters in it has no value to lose.
    @MainActor
    private func preferReadableScan(of project: DVDProject) {
        #if DEBUG
        _ = HandBrakeScanResult.collapseSelfTest
        #endif
        guard let active = project.source, let scan = project.scan, scan.looksCollapsed else { return }
        let better = project.knownScans
            .filter { $0.key != active.url && !$0.value.looksCollapsed && $0.value.titles.count > 1 }
            .max { $0.value.titles.count < $1.value.titles.count }
        guard let better,
              let source = project.allSources.first(where: { $0.url == better.key }) else {
            log("Scan: \(project.displayName) — HandBrake read this disc as ONE title of "
                + "\(Int(scan.titles.first?.duration ?? 0))s with no chapters. It can still be "
                + "ripped whole, but there are no boundaries to mark.", level: .warning)
            return
        }
        log("Scan: HandBrake collapsed \(active.url.lastPathComponent) into one title — "
            + "using \(source.url.lastPathComponent) instead (\(better.value.titles.count) titles). "
            + "Same disc, readable structure.", level: .warning)
        logProjectEvent(project.folderURL,
                        "Switched to \(source.url.lastPathComponent): the image scans as one "
                        + "title, the folder as \(better.value.titles.count)")
        switchActiveDisc(to: source, in: project)
    }

    /// Scan the discs beyond the active one, in order, reusing the same
    /// HandBrake. Failures are per-disc: a scratched second disc must not
    /// take the first one's result down with it.
    @MainActor
    private func scanOtherDiscs(of project: DVDProject, force: Bool,
                                handBrake: HandBrakeService) async {
        let others = project.allSources.filter { $0.url != project.source?.url }
        guard !others.isEmpty else { return }
        for other in others {
            if !force, project.scansBySource[other.url] != nil { continue }
            if !force, let stored = DiscScanStore.load(project: project.folderURL, source: other) {
                project.scansBySource[other.url] = stored
                log("Scan: \(other.url.lastPathComponent) was already read — Metadata/, no disc access")
                continue
            }
            do {
                let result = try await handBrake.scan(input: other.url)
                project.scansBySource[other.url] = result
                DiscScanStore.save(result, project: project.folderURL, source: other)
                log("Scan: \(result.titles.count) title(s) in \(other.url.lastPathComponent)")
                logProjectEvent(project.folderURL,
                                "Scanned \(other.url.lastPathComponent): \(result.titles.count) title(s)")
            } catch {
                log("Scan failed for \(other.url.lastPathComponent): \(error.localizedDescription)",
                    level: .warning)
            }
        }
    }

    /// Decode one filler frame for a scene row, once.
    ///
    /// Separate from the scrub arrows on purpose: those MOVE a chapter's
    /// poster frame and save that choice, which is a decision. These are just
    /// pictures of the scene, so nothing is remembered beyond the frame cache
    /// the decoder already keeps.
    @MainActor
    func ensureScrubFrame(session: ChapterRipSession, chapter: Int, offset: Int) async {
        guard offset > 0, session.scrubFrames[chapter]?[offset] == nil,
              let source = session.project.source ?? session.project.discs.compactMap(\.source).first
        else { return }
        let duration = session.title.chapters.first { $0.index == chapter }?.duration ?? 0
        guard duration > 0 else { return }
        // Claim the slot before awaiting, or eight rows appearing at once each
        // start the same decode.
        session.scrubFrames[chapter, default: [:]][offset] = nil
        do {
            let thumb = try await ChapterThumbnailService().scrubFrame(
                source: source.url, titleIndex: session.title.index,
                chapter: chapter, offsetSeconds: offset, chapterDuration: duration)
            session.scrubFrames[chapter, default: [:]][offset] = thumb
        } catch {
            // A frame that will not decode stays a placeholder. One bad sample
            // must not take the row with it.
        }
    }

    // MARK: - What the box says the disc has

    /// Read the Features line a metadata import wrote, say what titles it
    /// predicts, and record the wording — mapped or not.
    ///
    /// Every wording is counted, because the counts are the point: the mapping
    /// is meant to grow from what studios actually print rather than from
    /// guesses about it. After a handful of organizes, Settings can show what
    /// has turned up that nothing recognises yet.
    @MainActor
    func noteDiscFeatures(of project: DVDProject) {
        #if DEBUG
        DiscFeature.selfTest()
        #endif
        guard let raw = ProjectMetadataService.read(projectFolder: project.folderURL)?
            .fields["Features"], !raw.isEmpty else { return }
        let features = DiscFeature.split(raw)
        guard !features.isEmpty else { return }
        FeatureVocabulary.record(features, project: project.title)

        let reading = DiscFeature.read(features)
        if !reading.expected.isEmpty {
            let names = reading.expected.map(\.label).joined(separator: ", ")
            log("Features: this disc should carry \(names) — \(project.title)")
            logProjectEvent(project.folderURL, "Box lists: \(names)")
        }
        if !reading.unknown.isEmpty {
            // Not a warning. It is a note that the vocabulary has a gap, which
            // is only actionable once a few discs have shown the same gap.
            log("Features: nothing maps \(reading.unknown.joined(separator: ", ")) yet "
                + "— recorded for review")
        }
    }

    /// Feature wordings seen that nothing maps or ignores, commonest first.
    var unrecognisedFeatures: [(feature: String, count: Int, examples: [String])] {
        FeatureVocabulary.unrecognised()
    }

    // MARK: - Undoing a rip

    /// Bin every scene MKV a rip produced, so the boundaries can be redone.
    ///
    /// Wrong chapter markers are found AFTER the cuts exist, and there was no
    /// way back except deleting ten files in Finder and hoping you got the
    /// right ten.
    ///
    /// The whole-title Master is deliberately NOT binned. It lives in
    /// `Source/<disc>/MKV/` rather than with the cuts, it is the expensive
    /// thing (a disc pass), and keeping it is what makes the re-cut cost an
    /// ffmpeg copy instead of another read. Undo is about the boundaries being
    /// wrong, not the disc.
    func undoChapterRip(_ project: DVDProject) {
        let cuts = project.masterScenes
        guard !cuts.isEmpty else { return }
        guard let root = libraryRoot(for: project.folderURL) else {
            log("Recycle: \(project.displayName) is not inside a library root", level: .warning)
            return
        }
        var binned = 0
        var bytes = 0
        for cut in cuts {
            let (entry, error) = RecycleBin.bin(cut, project: project.folderURL, libraryRoot: root)
            if let entry {
                binned += 1
                bytes += entry.bytes
            } else if let error {
                log("Recycle: could not bin \(cut.lastPathComponent) — \(error)", level: .warning)
            }
        }
        guard binned > 0 else { return }
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let master = MasterStore.all(sourceURL: project.source?.url ?? project.folderURL,
                                     project: project.folderURL)
        log("Undo rip: \(binned) scene MKV(s) → bin (\(size), restorable for "
            + "\(RecycleBin.purgeAfterDays) days)"
            + (master.isEmpty ? "" : " — the whole-title master is kept, so re-cutting won't touch the disc"))
        logProjectEvent(project.folderURL, "Undid the rip: \(binned) scene MKV(s) binned")
        refreshProject(project)
    }

    // MARK: - Duplicate source folders

    /// Is the VIDEO_TS folder beside this project's disc image the same disc?
    ///
    /// Both copies cost 4–8 GB, so the answer is worth real disk. It is never
    /// acted on automatically: `SourceMigration` already establishes that
    /// moving a user's files is something they press a button for, and this is
    /// a bigger claim than moving — see `SourceDuplicate` for the file in this
    /// library that is named `.iso` and is not one.
    func checkForDuplicateSource(_ project: DVDProject, force: Bool = false) {
        #if DEBUG
        SourceDuplicate.selfTest()
        TitleScenes.selfTest()
        StashScraperImport.selfTest()
        SourceSections.selfTest()
        SceneStartMapping.selfTest()
        SceneFramePoints.selfTest()
        PerformerStore.selfTest()
        _ = Self.activityPartitionSelfTest
        // Both of these were written and then never called from anywhere, so
        // they were not tests, they were comments that compiled. SceneStills'
        // also asserted its first sample was strictly past 10% when the
        // formula puts it exactly ON 10% — it would have failed the first time
        // it ran.
        _ = SceneStills.selfTest
        _ = SlideshowSampler.selfTest
        _ = SceneCoverStore.selfTest
        MetadataSite.routingSelfTest()
        RipChoicesStore.cacheSelfTest()
        #endif
        let pairs = SourceDuplicate.pairs(in: project)
        guard !pairs.isEmpty, force || project.duplicateVerdict == nil else { return }
        Task { @MainActor in
            for pair in pairs {
                // Identical bytes are not the same question as a redundant
                // folder: a disc image HandBrake can't break into titles is
                // still rippable and no longer markable.
                let verdict = await SourceDuplicate.check(iso: pair.iso, videoTS: pair.videoTS)
                    .withCaveat(SourceDuplicate.scanCaveat(
                        imageTitles: project.knownScans[pair.iso]?.titles.count ?? 0,
                        folderTitles: project.knownScans[pair.videoTS]?.titles.count ?? 0))
                project.duplicateVideoTS = pair.videoTS
                project.duplicateVerdict = verdict
                log("Duplicate check — \(project.displayName): \(verdict.summary)",
                    level: verdict.isSafeToRemove ? .info : .warning)
                if verdict.isDuplicate {
                    logProjectEvent(project.folderURL, verdict.summary)
                    return  // Found the image this folder copies; stop looking.
                }
            }
        }
    }

    /// Move a confirmed-duplicate VIDEO_TS into the recycle bin.
    ///
    /// The bin, not `rm`: it is on the same volume so an 8 GB folder moves
    /// instantly, and the check that got us here read the IFOs but deliberately
    /// not all 8 GB of VOBs. Thirty days of "actually, put it back" is what
    /// buys the right to skip that read.
    func binDuplicateVideoTS(of project: DVDProject) {
        guard let folder = project.duplicateVideoTS,
              project.duplicateVerdict?.isSafeToRemove == true else { return }
        guard let root = libraryRoot(for: project.folderURL) else {
            log("Recycle: \(project.displayName) is not inside a library root", level: .warning)
            return
        }
        let (entry, error) = RecycleBin.bin(folder, project: project.folderURL, libraryRoot: root)
        if let entry {
            log("Recycle: \(entry.displayName) → bin "
                + "(\(ByteCountFormatter.string(fromByteCount: Int64(entry.bytes), countStyle: .file)), "
                + "restorable for \(RecycleBin.purgeAfterDays) days)")
            logProjectEvent(project.folderURL,
                            "Duplicate VIDEO_TS binned — the disc image is the surviving copy")
            project.duplicateVideoTS = nil
            project.duplicateVerdict = nil
            refreshProject(project)
        } else if let error {
            log("Recycle: could not bin \(folder.lastPathComponent) — \(error)", level: .warning)
        }
    }

    // MARK: - Recycle Bin

    /// The library root a project belongs to — the bin lives beside the
    /// library so binning is a rename rather than a copy over the network.
    func libraryRoot(for folder: URL) -> URL? {
        settings.libraryRoots.first { folder.path.hasPrefix($0.path) }
    }

    /// Bin a master whose MP4 now exists. Refuses otherwise — a master whose
    /// scenes were never rendered would leave them unwatchable AND
    /// unrenderable, which is the one outcome the whole design prevents.
    func binMasterIfFinished(_ master: URL, project: DVDProject) {
        #if DEBUG
        RecycleBin.selfTest()
        #endif
        guard settings.autoBinMasters else { return }
        guard let root = libraryRoot(for: project.folderURL) else { return }
        guard RecycleBin.canBin(master: master, project: project) else {
            log("Recycle: kept \(master.lastPathComponent) — its MP4 isn't there", level: .warning)
            return
        }
        let (entry, error) = RecycleBin.bin(master, project: project.folderURL, libraryRoot: root)
        if let entry {
            log("Recycle: \(entry.displayName) → bin "
                + "(\(ByteCountFormatter.string(fromByteCount: Int64(entry.bytes), countStyle: .file)),"
                + " restorable for \(RecycleBin.purgeAfterDays) days)")
            logProjectEvent(project.folderURL, "Master binned after encode: \(entry.displayName)")
        } else if let error {
            log("Recycle: could not bin \(master.lastPathComponent) — \(error)", level: .warning)
        }
    }

    /// Delete what has outlived the grace period, on launch. Said out loud —
    /// this is the only path that removes data without being asked.
    func purgeRecycleBins() {
        for root in settings.libraryRoots {
            let gone = RecycleBin.purgeExpired(libraryRoot: root)
            guard !gone.isEmpty else { continue }
            let bytes = gone.reduce(0) { $0 + $1.bytes }
            log("Recycle: deleted \(gone.count) file(s) older than \(RecycleBin.purgeAfterDays) days "
                + "(\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))")
        }
    }

    /// Every open condition in the library, for the bell. Derived from what is
    /// already in memory and recomputed when `projects` changes — a condition
    /// that could be stale would be worse than no badge at all.
    var notices: [AppNotice] {
        #if DEBUG
        _ = NoticeBuilder.selfTest
        #endif
        return NoticeBuilder.needsAttention(projects)
    }

    /// The scene whose details sheet is open. One scene at a time — it is a
    /// place you go, not a panel that accumulates.
    var activeSceneDetails: SceneDetailsTarget?

    /// The favourites shelf.
    var showingFavoriteScenes = false

    struct SceneDetailsTarget: Identifiable {
        let project: DVDProject
        /// nil when nothing has been cut yet — the scene is still only a range
        /// of chapters on the disc, and that is a thing you can WATCH.
        let file: URL?
        /// How to play it off the disc: which title, and where the scene
        /// starts. Present for every scene that has a disc behind it,
        /// including ripped ones, so "play the disc instead" stays available.
        let disc: DiscScene?

        struct DiscScene {
            let source: URL
            let titleIndex: Int
            let chapters: ClosedRange<Int>
            let duration: Double
        }

        /// The project is part of it. "disc#1-2" is the same string for every
        /// project whose title 1 has a scene starting at chapter 2, and
        /// `.sheet(item:)` uses this for view identity — so opening one such
        /// scene after another could reuse the first one's view and show the
        /// wrong disc's facts.
        var id: String {
            if let file { return file.path }
            return "\(project.folderURL.path)#disc"
                + "\(disc?.titleIndex ?? 0)-\(disc?.chapters.lowerBound ?? 0)"
        }
    }

    func openSceneDetails(_ file: URL, in project: DVDProject) {
        activeSceneDetails = SceneDetailsTarget(project: project, file: file, disc: nil)
    }

    /// Both, when both are known — a ripped scene still came off a disc, and
    /// its marks are still editable.
    func openSceneDetails(file: URL?, disc: SceneDetailsTarget.DiscScene?, in project: DVDProject) {
        activeSceneDetails = SceneDetailsTarget(project: project, file: file, disc: disc)
    }

    /// Open a scene that only exists on the disc.
    ///
    /// This used to route to the Scene Ripper, on the reasoning that a scene
    /// with no file has nothing to show. But it does: the disc is right there,
    /// and the whole point of marking scenes before ripping is deciding
    /// whether the marks are right — which you do by watching, not by reading
    /// chapter numbers. Editing is still one button away inside.
    func openSceneDetails(disc spec: SceneDetailsTarget.DiscScene, in project: DVDProject) {
        activeSceneDetails = SceneDetailsTarget(project: project, file: nil, disc: spec)
    }

    /// Fill a project's scans from the records in its own Metadata/ folder.
    /// Returns true if the ACTIVE disc was found — the caller can then skip
    /// HandBrake entirely.
    ///
    /// This is what makes "scan once, ever" true across machines: the record
    /// is keyed by the disc's identity, so it still matches after the project
    /// has been moved, renamed, or copied to another Mac. A record describing
    /// a different disc is ignored, not trusted.
    @MainActor
    @discardableResult
    func adoptStoredScans(_ project: DVDProject) -> Bool {
        #if DEBUG
        _ = TitleRole.selfTest
        #endif
        let found = DiscScanStore.loadAll(project: project.folderURL,
                                          sources: project.allSources,
                                          known: project.knownScans)
        return apply(found, to: project)
    }

    /// Put records read off the main actor into the project.
    @MainActor
    @discardableResult
    func apply(_ adoption: DiscScanStore.Adoption, to project: DVDProject) -> Bool {
        var gotActive = false
        for (url, scan) in adoption.scans {
            project.scansBySource[url] = scan
            guard url == project.source?.url else { continue }
            project.scan = scan
            gotActive = true
        }
        for problem in adoption.unreadable {
            // Loud on purpose: a record that won't read costs a whole disc
            // pass, and looks exactly like never having scanned it.
            log("\(project.displayName): scan record unreadable — \(problem)", level: .warning)
        }
        return gotActive
    }

    /// Change one Title's Role by hand. Sticky: the proposal never overrides
    /// it again, and it is written to the disc's record immediately — the same
    /// rule scene choices follow, so nothing is lost by not pressing save.
    @MainActor
    func setTitleRole(_ role: TitleRole?, title index: Int, of project: DVDProject) {
        guard let source = project.source, var scan = project.scan else { return }
        if let role {
            // Not the old proposal's reason — that reason argued for a
            // different Role, and keeping it makes the record read as a
            // contradiction ("extra — under 30s").
            scan.roles[index] = TitleRoleChoice(role: role, reason: "chosen by hand", userSet: true)
        } else {
            scan.roles[index] = nil          // back to whatever the app proposes
        }
        project.scan = scan
        project.scansBySource[source.url] = scan
        DiscScanStore.save(scan, project: project.folderURL, source: source)
        let choice = scan.effectiveRoles[index]
        log("Title \(index) of \(project.displayName): \(choice?.role.label ?? "?")"
            + (role == nil ? " (suggested)" : " (set by hand)"))
    }

    /// Set the unified TitleKind for a title, updating both the scan's role
    /// and persisting the change.
    func setTitleKind(_ kind: TitleKind, title index: Int, of project: DVDProject) {
        guard project.persistRole(kind.role, title: index, reason: "chosen by hand") else { return }
        log("Title \(index) of \(project.displayName): \(kind.label) (set by hand)")
    }

    /// Read the disc's own scan record when this Mac hasn't got one loaded.
    ///
    /// The record is the truth and the library cache is a disposable
    /// accelerator (ADR 0001) — but only the web viewer acted like it. The
    /// Mac app read the record inside `performScan` and nowhere else, so a
    /// project whose cached scan had been dropped (the source's mtime moved,
    /// or the cache was never written) showed as never scanned until somebody
    /// pressed Scan Disc — which then "scanned" in under a second, because
    /// all it did was read the file that was there the whole time.
    ///
    /// Costs a few small reads in `Metadata/` and only when there is nothing
    /// loaded, so revisiting a project that already has its scan is free.
    @MainActor
    func adoptStoredScansIfNeeded(_ project: DVDProject) {
        guard !project.isScanning, scansInFlight[project.folderURL] == nil else { return }
        // EVERY disc in the folder that has no scan loaded, not just the case
        // where the active one is missing. That guard was `project.scan ==
        // nil`, so the moment disc 1 had its titles, disc 2's record was never
        // read — and the Scenes shelf, which walks every scan the project
        // holds, could only ever show the disc you happened to be pointing at.
        let known = project.knownScans
        let missing = project.allSources.filter { known[$0.url] == nil }
        guard !missing.isEmpty else { return }
        let folder = project.folderURL
        Task { @MainActor in
            let found = await Task.detached(priority: .userInitiated) {
                DiscScanStore.loadAll(project: folder, sources: missing, known: known)
            }.value
            guard !found.scans.isEmpty || !found.unreadable.isEmpty else { return }
            let hadActive = project.scan != nil
            if apply(found, to: project), !hadActive {
                log("Scan: \(project.displayName) read from its own record — no disc access")
            }
        }
    }

    // MARK: - One-button Organize pipeline

    /// Projects currently running the full pipeline (drives the button spinner).
    var organizePipelineRunning: Set<URL> = []

    /// The big black button: organize the folder → scan the disc → find the
    /// metadata, automatically. Each stage's check mark derives from the
    /// project itself (layout present / scan persisted / metadata.md exists).
    /// Metadata auto-ingests on an exact match; otherwise the browser stays
    /// open for the user to finish.
    /// What the Organize button says while it works, per project folder. The
    /// steps come from this method's own stages plus "@step" lines streamed
    /// live out of organize-dvd.zsh.
    var organizeStatus: [URL: String] = [:]

    /// The four things Organize does, in order — and the four tiles under it.
    /// Each one is also runnable on its own from its tile.
    enum OrganizeStep: String, CaseIterable, Identifiable {
        case tidy, scan, metadata, scenes
        var id: String { rawValue }

        var title: String {
            switch self {
            case .tidy: "Tidy"
            case .scan: "Scan Disc"
            case .metadata: "Find Metadata"
            case .scenes: "Detect Scenes"
            }
        }

        var icon: String {
            switch self {
            case .tidy: "sparkles"
            case .scan: "magnifyingglass"
            case .metadata: "globe"
            case .scenes: "wand.and.stars"
            }
        }
    }

    /// The step running right now, per folder, and the ones that finished this
    /// run — the tiles read both to fill, pulse, then show their check.
    var organizeStep: [URL: OrganizeStep] = [:]
    var organizeFinished: [URL: Set<OrganizeStep>] = [:]
    /// How far the running step has got, 0…1 — the tile's fill.
    var organizeProgress: [URL: Double] = [:]

    func setStepProgress(_ value: Double, for folder: URL) {
        organizeProgress[folder] = min(max(value, 0), 1)
    }

    /// Some steps can count (frames decoded, folders swept) and some can't —
    /// HandBrake's scan and a web search report nothing at all. Those get a
    /// bar that eases toward 90% over the step's typical duration and only
    /// reaches the end when the work actually ends. It never claims to be
    /// finished before it is; it just stops pretending the wait is uniform.
    private func creep(_ step: OrganizeStep, expected: TimeInterval, for folder: URL) {
        Task { @MainActor in
            let start = Date()
            while organizeStep[folder] == step {
                let elapsed = Date().timeIntervalSince(start) / max(expected, 1)
                setStepProgress(0.9 * (1 - exp(-2.0 * elapsed)), for: folder)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    func setOrganizeStatus(_ text: String, for folder: URL) {
        organizeStatus[folder] = text
    }

    /// `expected` starts the eased bar; steps that can count their own work
    /// pass nil and drive setStepProgress themselves.
    private func beginStep(_ step: OrganizeStep, _ text: String, for folder: URL,
                           expected: TimeInterval? = nil) {
        organizeStep[folder] = step
        organizeStatus[folder] = text
        setStepProgress(0, for: folder)
        if let expected { creep(step, expected: expected, for: folder) }
    }

    private func finishStep(_ step: OrganizeStep, for folder: URL) {
        organizeFinished[folder, default: []].insert(step)
        setStepProgress(1, for: folder)
        if organizeStep[folder] == step { organizeStep[folder] = nil }
    }

    /// Folders waiting their turn, in the order they were asked for.
    var organizeQueue: [URL] = []
    /// What the press asked for, for the folders that asked for something
    /// specific. A plan belongs to a PRESS, not to a folder — the pipeline
    /// takes it out on the way past, so the next Organize on the same project
    /// starts from whatever that press says.
    private var organizePlans: [URL: OrganizePlan] = [:]
    private var organizeWorkerRunning = false

    /// Queue a project. Discs are read one at a time — two HandBrake scans and
    /// two makemkvcon passes over the same NAS share fight each other for the
    /// same spindle and finish slower than doing them in order. Everything
    /// lives on the view model, so the user can walk the library while it runs.
    ///
    /// `plan` defaults to `.automatic`, which is the hands-free press and the
    /// only thing the batch button, the automation server and the web viewer
    /// ever ask for. A re-run on an already-organized project passes the steps
    /// the user picked instead — see `OrganizePlan`.
    func runFullOrganize(_ project: DVDProject, plan: OrganizePlan = .automatic) {
        let folder = project.folderURL
        guard !organizePipelineRunning.contains(folder), !organizeQueue.contains(folder) else { return }
        organizePlans[folder] = plan
        let job = ConversionJob(sourceURL: folder, jobType: .organize)
        job.steps = [
            ConversionJob.JobStep(label: "Tidy"),
            ConversionJob.JobStep(label: "Scan Disc"),
            ConversionJob.JobStep(label: "Find Metadata"),
            ConversionJob.JobStep(label: "Detect Scenes")
        ]
        jobs.append(job)
        organizeQueue.append(folder)
        // Acknowledge the CLICK, synchronously, before any await exists to
        // swallow it. Everything the tiles and the button read used to be set
        // inside organizePipeline, which is reached after the worker's browser
        // readiness check — a network call that waits up to 25 s on a
        // Cloudflare page. So the button sat there saying "Organize" and the
        // machine looked broken. A queued project says so and names its place
        // in line; the one about to run says it is starting.
        organizeStatus[folder] = organizeQueue.count > 1
            ? "Queued — \(organizeQueue.count) in line"
            : "Starting…"
        startOrganizeWorker()
    }

    /// What the sidebar shows for a project: running, or its place in line.
    func organizeQueuePosition(_ folder: URL) -> Int? {
        organizeQueue.firstIndex(of: folder).map { $0 + 1 }
    }

    /// Folders whose organize the user has asked to stop.
    ///
    /// A flag rather than `Task.cancel()`: the metadata legs are hidden
    /// WKWebViews driven through continuations, and cancelling the Swift task
    /// around one leaves the web view loading and the continuation never
    /// resumed. Every phase asks this instead, at points where stopping leaves
    /// the project in a state somebody can look at.
    private var organizeCancelled: Set<URL> = []

    func isOrganizeCancelled(_ folder: URL) -> Bool { organizeCancelled.contains(folder) }

    /// Stop an organize — queued or running.
    ///
    /// Cancel used to reach `currentTask`, which is the rip/encode task. The
    /// organize pipeline runs on the organize worker, so Cancel marked the job
    /// cancelled on screen and the scrapers carried on underneath — including
    /// an AdultEmpire match the user could already see was the wrong disc.
    func cancelOrganize(_ folder: URL) {
        if let queued = organizeQueue.firstIndex(of: folder) {
            organizeQueue.remove(at: queued)
        }
        organizePlans[folder] = nil
        organizeCancelled.insert(folder)
        organizeStatus[folder] = nil
        organizeStep[folder] = nil
        if let job = jobs.first(where: { $0.sourceURL == folder && $0.jobType == .organize }) {
            job.status = .cancelled
            job.currentMessage = "Stopped by user"
        }
        log("Organize stopped for \(folder.lastPathComponent)", level: .warning)
    }

    /// Wait up to `seconds` for `done()`, giving up early if the user stopped
    /// this project. Replaces a flat `Task.sleep(45)`, which is why Cancel
    /// appeared to do nothing for up to three quarters of a minute per leg.
    private func waitForLookup(_ folder: URL, seconds: Int,
                               done: @escaping () -> Bool) async -> Bool {
        for _ in 0..<(seconds * 4) {
            if done() { return true }
            if organizeCancelled.contains(folder) { return false }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return done()
    }

    /// The once-per-batch scraper readiness check, in flight. Awaited by the
    /// metadata step rather than by the worker, so the tidy tile can start
    /// moving the instant the button is pressed.
    private var readinessCheck: Task<Void, Never>?

    private func startOrganizeWorker() {
        guard !organizeWorkerRunning else { return }
        organizeWorkerRunning = true
        Task { @MainActor in
            defer { organizeWorkerRunning = false }
            // Ask the scraper session ONCE, before the batch — not per lookup.
            // Rediscovering it per project is what turns one expired cookie
            // into forty projects that each quietly came back with nothing.
            //
            // STARTED here, AWAITED at the metadata step. It used to be
            // awaited right here, which made a network call that can sit on a
            // Cloudflare page for 25 seconds the first thing between pressing
            // Organize and anything moving on screen. Tidy needs nothing from
            // it, so Tidy no longer waits for it — only the step that actually
            // uses the session does. Once per batch either way.
            readinessCheck = AppSettings.shared.iafdBrowserFetch ? Task { @MainActor in
                // Logged either way. Only the challenged case used to say
                // anything, so a slow or wedged check was a step sitting at 0%
                // with an empty log — the next line written is the one AFTER
                // this await, so silence here reads as the app doing nothing.
                self.log("IAFD session: checking the browser can reach the site…")
                let state = await BrowserSession.shared.checkReadiness()
                if case .challenged(let why) = state {
                    self.log("IAFD session needs a person — \(why). Continuing without performer "
                             + "names; scenes can be renamed from the breakdown later.", level: .warning)
                } else {
                    self.log("IAFD session: ready")
                }
            } : nil
            while !organizeQueue.isEmpty {
                let folder = organizeQueue.removeFirst()
                guard let project = projects.first(where: { $0.folderURL == folder }) else { continue }
                // ponytail: find the job that was created in runFullOrganize — it is the one job for this folder with type .organize
                if let job = jobs.first(where: { $0.sourceURL == folder && $0.jobType == .organize }) {
                    job.status = .running
                }
                await organizePipeline(project)
                if let job = jobs.first(where: { $0.sourceURL == folder && $0.jobType == .organize }) {
                    job.status = .completed
                    // Work changed the folder, so the page's file snapshot is a
                    // description of the world before it. Cheap to retake, and a
                    // stale one hides the file the job just produced.
                    ProjectSnapshot.invalidateAll()
                    job.finishedAt = Date()
                }
            }
        }
    }

    @MainActor
    private func organizePipeline(_ project: DVDProject) async {
        let folder = project.folderURL
        organizePipelineRunning.insert(folder)
        organizeCancelled.remove(folder)
        let job = jobs.first(where: { $0.sourceURL == folder && $0.jobType == .organize })
        // What this press asked for. Taken out on the way past: the next press
        // brings its own answer, and a plan left behind would silently apply
        // to an Organize somebody meant as the hands-free one.
        let plan = organizePlans.removeValue(forKey: folder) ?? .automatic
        #if DEBUG
        _ = OrganizePlan.selfTest
        #endif
        // Checked between phases. Each phase leaves the project in a state
        // somebody can look at, so stopping at a boundary is a real stop
        // rather than a half-written folder.
        func stopped() -> Bool { organizeCancelled.contains(folder) }
        do {
            defer {
                organizePipelineRunning.remove(folder)
                organizeStatus[folder] = nil
                organizeStep[folder] = nil
                organizeCancelled.remove(folder)
            }
            organizeFinished[folder] = []
            if let picked = plan.steps {
                log("Organize \(project.title): re-running "
                    + picked.map(\.title).sorted().joined(separator: ", "))
            }
            // 1 — Tidy: put everything where it belongs, then take out the
            // junk macOS and Synology leave behind.
            var current = projects.first { $0.folderURL == folder } ?? project
            if plan.runs(.tidy, auto: true) {
                beginStep(.tidy, "Organizing folder…", for: folder, expected: 12)
                job?.advance(step: 0, progress: 0)
                // Saved source pages import NATIVELY before the zsh pass:
                // the script skips its own python import once metadata.md
                // exists, which is how that path retires without editing it.
                await importSavedMetadataPages(of: current)
                await organizeFolderAsync(folder)
                current = projects.first { $0.folderURL == folder } ?? project
                tidyProject(current)
                finishStep(.tidy, for: folder)
                job?.finish(step: 0)
                if stopped() { return }
            }

            // The disc scan and the metadata lookups touch nothing in common
            // — one waits on HandBrake reading the disc, the others on the
            // network — so they run together instead of end to end. The file
            // moves above must finish first: organize renames cover art, and
            // a download landing mid-rename would race it.
            let needsScan = current.source != nil
                && plan.runs(.scan, auto: current.scan == nil)
            // Marketplace runs when there's no metadata.md OR no cover art —
            // art is the thing only Marketplace provides, and gating purely on
            // metadata.md meant a folder that had one (from an IAFD-only or
            // hand-written import) never got its covers. The scraper still
            // never overwrites metadata.md and leaves good art alone.
            let needsMetadata = plan.runs(
                .metadata, auto: current.metadataMD == nil || current.coverFront == nil)
            var marketplaceReason: String?
            var iafdReason: String?
            if (needsScan || needsMetadata), !stopped() {
                beginStep(needsScan ? .scan : .metadata,
                          needsScan && needsMetadata
                          ? "Reading the disc and searching for metadata…"
                          : (needsScan ? "Reading the disc's titles (HandBrake)…"
                                       : "Searching Adult DVD Marketplace…"),
                          for: folder, expected: needsScan ? 30 : 45)
                let stepIndex = needsScan ? 1 : 2
                job?.advance(step: stepIndex, progress: 0)
                // A planned scan is FORCED: the stored record is the whole
                // reason the automatic path skips this step, so answering a
                // re-run from it would make the tick box do nothing.
                let forceScan = plan.steps?.contains(.scan) == true
                async let scanned: Void = {
                    if needsScan { await self.scanSourceAsync(current, force: forceScan) }
                }()
                async let looked: String? = { needsMetadata ? await self.autoFetchMarketplace(for: current) : nil }()
                let (_, marketMiss) = await (scanned, looked)
                marketplaceReason = marketMiss
                current = projects.first { $0.folderURL == folder } ?? current
            }
            if needsScan {
                finishStep(.scan, for: folder)
                job?.finish(step: 1)
            }
            // Organize is the hands-free button: it scrapes BOTH sources
            // itself. Marketplace first (its exact-match import chains into
            // IAFD on success); IAFD alone if that found nothing. The picker
            // only appears when neither could match on its own — the Find
            // Metadata button is the deliberate, choose-a-service path.
            // Asks for a breakdown that NAMES people, not for any scene
            // rows at all. AdultEmpire's nameless rows counted as a finished
            // breakdown, so this whole step — AdultEmpire and IAFD both — was
            // skipped on projects that had never been near IAFD.
            if stopped() { return }
            let wantsMetadata = plan.runs(.metadata, auto: current.metadataMD == nil
                || ProjectMetadataService.read(projectFolder: folder)?.hasUsableBreakdown != true)
            if wantsMetadata {
                beginStep(.metadata, "Searching AdultEmpire, then IAFD…", for: folder, expected: 60)
                job?.advance(step: 2, progress: 0)
                // Where the readiness check is finally needed. Started once
                // when the batch began; by now it has almost always finished,
                // and if it hasn't this is the step that genuinely cannot go
                // without it.
                await readinessCheck?.value
                await autoFetchAdultEmpire(for: current)
                if stopped() { return }
                current = projects.first { $0.folderURL == folder } ?? current
                noteDiscFeatures(of: current)
                let reason = await autoFetchIAFD(for: current)
                current = projects.first { $0.folderURL == folder } ?? current
                ProjectMetadataService.invalidate(folder)
                // Surface it on the project rather than burying it in the log:
                // a scene breakdown is what the rip names come from, so a
                // silent miss here costs real work later.
                iafdReason = reason
            }
            // Judge BOTH halves: the covers and release facts come from
            // Marketplace, the scene breakdown from IAFD, and either can miss
            // on its own. Whichever is short is what the banner says.
            //
            // Unconditional, including on a re-run that skipped metadata: this
            // reads the folder rather than this run, so it is also what clears
            // a banner whose gap somebody has since filled in by hand.
            noteMetadataGaps(for: folder, marketplace: marketplaceReason, iafd: iafdReason)
            // The tick, though, is a claim about this run. A re-run with
            // metadata unticked used to show a finished Find Metadata step it
            // never performed.
            if needsMetadata || wantsMetadata {
                finishStep(.metadata, for: folder)
                job?.finish(step: 2)
            }
            // 4 — Detect Scenes: decode the main title's chapter frames and
            // work out the scene starts, saved for the ripper. Headless here;
            // the tile is what opens the ripper to look at them.
            //
            // Only when there is a breakdown to name them from. Detection is a
            // disc pass — a frame decoded per chapter — and boundaries found
            // without a cast produce scenes called "Scene 1" and nothing else,
            // which is work you redo by hand the moment the lookup lands. So
            // the expensive half waits for the cheap half to succeed.
            //
            // A plan overrides the breakdown rule, because it is the same
            // person saying so out loud — but not the scan rule: there is
            // nothing to decode chapter frames from without one.
            let named = ProjectMetadataService.read(projectFolder: folder)?
                .hasUsableBreakdown == true
            if stopped() { return }
            if current.scan != nil, plan.runs(.scenes, auto: named) {
                beginStep(.scenes, "Detecting scenes from the chapter frames…", for: folder)
                job?.advance(step: 3, progress: 0)
                await detectScenesHeadless(for: current)
                finishStep(.scenes, for: folder)
                job?.finish(step: 3)
            } else if current.scan != nil, plan.steps == nil {
                // Only the automatic path explains itself here. A plan that
                // left Detect Scenes unticked needs no reason given back to
                // the person who unticked it.
                log("Scenes: skipped for \(current.title) — no breakdown to name them from. "
                    + "Detect Scenes in the ripper when metadata lands.")
            }
        }
    }

    /// Remove the junk from every folder of a project — macOS's "._" sidecars
    /// and .DS_Store, plus thumbnails left beside videos by older builds.
    func tidyProject(_ project: DVDProject) {
        #if DEBUG
        _ = AppleDouble.selfTest
        #endif
        // Thumbnails first, per folder: that path re-decodes each preview into
        // the local cache before deleting the in-folder JPG, so the file
        // browser doesn't lose its frames. It needs the videos beside them,
        // which is why it stays per-directory.
        var dirs = [project.folderURL]
        dirs += (try? FileManager.default.contentsOfDirectory(
            at: project.folderURL, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]))?
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                && $0.lastPathComponent != "@eaDir" } ?? []
        for (index, dir) in dirs.enumerated() {
            setStepProgress(Double(index) / Double(max(dirs.count, 1)), for: project.folderURL)
            let junk = clutter(in: dir)
            if !junk.sidecars.isEmpty || !junk.thumbs.isEmpty {
                tidyFolder(dir, in: project)
            }
        }
        // Then the hidden files, over the WHOLE tree. The loop above only sees
        // one level, so 795 "._" sidecars measured across this library were
        // sitting in Source/<disc>/MKV/ and Scenes/ where no tidy reached them.
        // Deleted outright rather than binned: a resource-fork sidecar and a
        // Finder window position are regenerable noise, not anybody's work.
        // The recycle bin is for masters, which cost hours of disc reads.
        let hidden = AppleDouble.clutter(under: project.folderURL)
        var removed = 0
        for url in hidden where (try? FileManager.default.removeItem(at: url)) != nil {
            removed += 1
        }
        if removed > 0 {
            log("Tidy \(project.title): removed \(removed) hidden file\(removed == 1 ? "" : "s")")
            logProjectEvent(project.folderURL, "Removed \(removed) hidden file\(removed == 1 ? "" : "s")")
        }
    }

    /// The auto-detector without the window: generate the main title's chapter
    /// frames, read the scene starts out of them, and save them so the ripper
    /// opens with the boundaries already set.
    @MainActor
    func detectScenesHeadless(for project: DVDProject) async {
        guard let scan = project.scan,
              let title = scan.titles.first(where: { $0.index == scan.mainFeature })
                ?? scan.titles.max(by: { $0.duration < $1.duration }),
              !title.chapters.isEmpty
        else { return }
        let session = ChapterRipSession(project: project, title: title)
        loadCachedChapterFrames(for: session)
        if session.thumbsState != .ready {
            generateChapterFrames(for: session)
            // Frames stream in on their own task; wait for the run to land
            // (the pipeline is already minutes long, this is seconds). This
            // step CAN count itself — one frame per chapter — so the bar is
            // the real fraction decoded, not an estimate.
            let total = Double(max(title.chapters.count, 1))
            for _ in 0..<600 where session.thumbsState == .loading {
                setStepProgress(Double(session.chapterThumbs.count) / total,
                                for: project.folderURL)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        if session.autoDetectScenes() {
            log("Detect Scenes: \(session.sceneStarts.count) scene start(s) for \(project.title)")
            logProjectEvent(project.folderURL,
                            "Auto-detected \(session.sceneStarts.count) scene start(s) on title \(title.index)")
        } else {
            log("Detect Scenes: no fade-ins found in \(project.title) — set them by hand in Export Scenes",
                level: .warning)
        }
    }

    /// The Detect Scenes tile: open Export Scenes on the main title with the
    /// detector armed. An unscanned disc gets scanned first rather than the
    /// click doing nothing — the tile's job is to end with the window open.
    func detectScenesAndOpen(_ project: DVDProject) {
        Task { @MainActor in
            var current = project
            if current.scan == nil {
                beginStep(.scan, "Reading the disc's titles (HandBrake)…", for: current.folderURL, expected: 30)
                await scanSourceAsync(current)
                organizeStep[current.folderURL] = nil
                organizeStatus[current.folderURL] = nil
                current = projects.first { $0.folderURL == project.folderURL } ?? current
            }
            guard let scan = current.scan,
                  let title = scan.titles.first(where: { $0.index == scan.mainFeature })
                    ?? scan.titles.max(by: { $0.duration < $1.duration })
            else {
                log("Detect Scenes: the disc has no readable titles — try Scan Disc", level: .warning)
                return
            }
            previewFile = nil
            openChapterPicker(project: current, title: title)
            activeChapterSession?.autoDetectWhenReady = true
        }
    }

    /// Headless Marketplace lookup: the same browser controller the sheet
    /// uses, driven off-screen. Its exact-match rule navigates to the
    /// product page and hands the HTML to the scraper; anything less than an
    /// exact match is left for the user.
    @MainActor
    @discardableResult
    func autoFetchMarketplace(for project: DVDProject) async -> String? {
        let site = "Marketplace"
        let controller = MetadataBrowserController()
        // Switched off in the Find Metadata chooser: the automatic legs write
        // nothing at all. Organize still tidies, scans and reports the gap, so
        // the project lands in the Needs Attention list with its lookup left
        // for a person — which is the whole point of turning it off.
        guard metadataAutoMatch else {
            log("\(site): automatic matching is off — \(project.title) left for Find Metadata")
            return "\(site) skipped — automatic matching is off; use Find Metadata to pick the page"
        }
        var finished = false
        var missed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            controller.onExactMatch = { [weak self] in
                Task { @MainActor in
                    // Say WHICH page it took. An automatic match that writes
                    // silently is one you only discover by noticing the cast
                    // is somebody else's, and metadata.md is never overwritten
                    // — so a wrong match is expensive to walk back.
                    self?.log("\(site) matched \(project.title) → "
                              + (controller.currentURL?.absoluteString ?? "?"))
                    await self?.importMetadata(from: controller, into: project)
                    if !finished { finished = true; continuation.resume() }
                }
            }
            controller.searchMarketplace(title: project.title)
            // A search that never resolves must not stall the pipeline — and
            // must not ignore Cancel for 45 seconds either.
            Task { @MainActor in
                let matched = await self.waitForLookup(project.folderURL, seconds: 45) { finished }
                if !finished {
                    finished = true
                    if !matched, self.isOrganizeCancelled(project.folderURL) {
                        self.log("Marketplace: stopped for \(project.title)", level: .warning)
                    } else {
                        self.log("Marketplace: no exact match for \(project.title) — use Find Metadata to pick",
                                 level: .warning)
                        missed = true
                    }
                    controller.stop()
                    continuation.resume()
                }
            }
        }
        return missed
            ? "Adult DVD Marketplace found no exact match — cover art and release facts are missing"
            : nil
    }

    /// Headless AdultEmpire lookup, same shape as the Marketplace one.
    ///
    /// Worth its own leg rather than folding into Marketplace's: it is the
    /// only source that knows the disc's real runtime, its production year as
    /// distinct from its release date, and — from its Features list — which
    /// extra titles the disc carries.
    @MainActor
    @discardableResult
    func autoFetchAdultEmpire(for project: DVDProject) async -> String? {
        let site = "AdultEmpire"
        let controller = MetadataBrowserController()
        // Switched off in the Find Metadata chooser: the automatic legs write
        // nothing at all. Organize still tidies, scans and reports the gap, so
        // the project lands in the Needs Attention list with its lookup left
        // for a person — which is the whole point of turning it off.
        guard metadataAutoMatch else {
            log("\(site): automatic matching is off — \(project.title) left for Find Metadata")
            return "\(site) skipped — automatic matching is off; use Find Metadata to pick the page"
        }
        var finished = false
        var missed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            controller.onExactMatch = { [weak self] in
                Task { @MainActor in
                    // Say WHICH page it took. An automatic match that writes
                    // silently is one you only discover by noticing the cast
                    // is somebody else's, and metadata.md is never overwritten
                    // — so a wrong match is expensive to walk back.
                    self?.log("\(site) matched \(project.title) → "
                              + (controller.currentURL?.absoluteString ?? "?"))
                    await self?.importMetadata(from: controller, into: project)
                    if !finished { finished = true; continuation.resume() }
                }
            }
            controller.searchAdultEmpire(title: project.title)
            Task { @MainActor in
                let matched = await self.waitForLookup(project.folderURL, seconds: 45) { finished }
                if !finished {
                    finished = true
                    if !matched, self.isOrganizeCancelled(project.folderURL) {
                        self.log("AdultEmpire: stopped for \(project.title)", level: .warning)
                    } else {
                        self.log("AdultEmpire: no exact match for \(project.title)", level: .warning)
                        missed = true
                    }
                    controller.stop()
                    continuation.resume()
                }
            }
        }
        return missed ? "AdultEmpire found no exact match — runtime, features and scene titles are missing" : nil
    }

    // MARK: - Project event log

    /// Append one timestamped line to <project>/eventlog.txt — the project's
    /// own durable history (scans, rips, organize runs, metadata imports).
    /// Best-effort and off-main; the file is previewable in-app like any
    /// other text file.
    func logProjectEvent(_ folder: URL, _ message: String) {
        Task.detached(priority: .utility) {
            let file = folder.appendingPathComponent("eventlog.txt")
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let line = "[\(formatter.string(from: Date()))] \(message)\n"
            if FileManager.default.fileExists(atPath: file.path),
               let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? line.write(to: file, atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: - Chapter-Group Rips

    /// Same thing, by title INDEX — the scene pop-up knows which title it is
    /// playing but not the HandBrakeTitle it came from.
    func openChapterPickerForTitle(project: DVDProject, titleIndex: Int) {
        guard let title = project.scan?.titles.first(where: { $0.index == titleIndex })
            ?? project.discs.compactMap({ $0.scan }).flatMap({ $0.titles })
                .first(where: { $0.index == titleIndex })
        else {
            log("Scene Ripper: title \(titleIndex) isn't in \(project.title)'s scan", level: .warning)
            return
        }
        openChapterPicker(project: project, title: title)
    }

    func openChapterPicker(project: DVDProject, title: HandBrakeTitle) {
        let session = ChapterRipSession(project: project, title: title)
        activeChapterSession = session
        loadCachedChapterFrames(for: session)
        // Frames generate themselves on open (cache makes revisits free) —
        // pressing a button every time was pointless.
        if session.thumbsState != .ready {
            generateChapterFrames(for: session)
        }
    }

    /// Instant, free: show previously generated chapter frames from the local
    /// cache. Never touches the NAS — fresh generation is a button press.
    /// Partial caches (a run cut short) show what they have; the Generate
    /// button stays to finish the rest.
    func loadCachedChapterFrames(for session: ChapterRipSession) {
        guard session.thumbsState == .idle,
              let source = session.project.source ?? session.project.discs.compactMap(\.source).first
        else { return }
        let cached = ChapterThumbnailService.cached(source: source.url, titleIndex: session.title.index)
        guard !cached.isEmpty else { return }
        session.chapterThumbs = cached
        if cached.count >= session.title.chapters.count {
            session.thumbsState = .ready
        }
    }

    /// Decode the first frame of every chapter (Generate Chapter Frames
    /// button). Mounts the ISO if needed, reads the exact cell offsets from
    /// the IFO, streams frames into the picker as they land, and caches them
    /// in Application Support so the next visit is instant.
    func generateChapterFrames(for session: ChapterRipSession) {
        guard session.thumbsState != .loading,
              let source = session.project.source ?? session.project.discs.compactMap(\.source).first
        else { return }
        session.thumbsState = .loading
        let title = session.title
        log("Chapter frames: decoding \(title.chapters.count) first frame(s) for title \(title.index)…")
        Task { [weak self] in
            do {
                let thumbs = try await ChapterThumbnailService().thumbnails(
                    source: source.url, titleIndex: title.index, chapterCount: title.chapters.count
                ) { chapter, thumb in
                    Task { @MainActor in session.chapterThumbs[chapter] = thumb }
                }
                await MainActor.run {
                    session.chapterThumbs = thumbs
                    session.thumbsState = .ready
                    self?.log("Chapter frames: \(thumbs.count) generated for title \(title.index)")
                    // Opened from the Detect Scenes tile: the frames ARE the
                    // detector's input, so run it the moment they land.
                    if session.autoDetectWhenReady {
                        session.autoDetectWhenReady = false
                        _ = session.autoDetectScenes()
                    }
                }
            } catch {
                let reason = (error as? ChapterThumbError) == .scrambled
                    ? "disc is CSS-scrambled" : error.localizedDescription
                await MainActor.run {
                    session.thumbsState = .unavailable(reason)
                    self?.log("Chapter frames failed: \(reason)", level: .warning)
                }
            }
        }
    }

    /// Step a chapter's preview ±1 second (the scrub arrows on a chip).
    func stepChapterFrame(for session: ChapterRipSession, chapter: Int, delta: Int) {
        let current = session.scrubOffset[chapter] ?? 0
        scrubChapterFrame(for: session, chapter: chapter, toSecond: max(0, current + delta))
    }

    /// Show the frame at an absolute second within a chapter — arrows,
    /// timeline clicks, and playback all land here. Frames decode off the
    /// disc on demand and every one is cached, so revisits are instant.
    func scrubChapterFrame(for session: ChapterRipSession, chapter: Int, toSecond second: Int) {
        if session.playingChapter == chapter { session.playingChapter = nil }
        guard !session.scrubBusy.contains(chapter),
              let source = session.project.source ?? session.project.discs.compactMap(\.source).first
        else { return }
        let duration = session.title.chapters.first { $0.index == chapter }?.duration ?? 0
        let current = session.scrubOffset[chapter] ?? 0
        let next = min(max(0, second), max(0, Int(duration) - 1))
        guard next != current else { return }
        session.scrubOffset[chapter] = next
        guard next > 0, session.scrubFrames[chapter]?[next] == nil else { return }
        session.scrubBusy.insert(chapter)
        let title = session.title
        Task { [weak self] in
            do {
                let thumb = try await ChapterThumbnailService().scrubFrame(
                    source: source.url, titleIndex: title.index,
                    chapter: chapter, offsetSeconds: next, chapterDuration: duration)
                await MainActor.run {
                    session.scrubFrames[chapter, default: [:]][next] = thumb
                    session.scrubBusy.remove(chapter)
                    // Where you stopped IS the frame that shows this scene —
                    // remember it so the card keeps showing it next time.
                    session.saveChoices()
                }
            } catch {
                await MainActor.run {
                    session.scrubBusy.remove(chapter)
                    session.scrubOffset[chapter] = current
                    self?.log("Chapter scrub failed: \(error.localizedDescription)", level: .warning)
                }
            }
        }
    }

    /// Contact sheets being built right now, keyed by the scene's first
    /// chapter, with how far along they are.
    var contactSheetProgress: [String: Double] = [:]

    /// Title AND first chapter. Keyed on the chapter alone, title 1's scene at
    /// chapter 2 and title 5's scene at chapter 2 were one entry: the second
    /// card showed the first one's "Generating…", and asking for it hit the
    /// already-running guard and silently did nothing.
    static func sheetKey(title: Int, group: ChapterGroup) -> String {
        "t\(title)#\(group.range.lowerBound)"
    }

    /// Build a contact sheet for a scene that hasn't been ripped yet, straight
    /// off the disc. Twelve frames spread across the scene, gridded into one
    /// image in Screens/ — enough to see what a scene IS before spending a
    /// disc read and an encode on finding out.
    func makeContactSheet(for session: ChapterRipSession, group: ChapterGroup) {
        buildContactSheet(project: session.project, title: session.title, group: group)
    }

    /// Same thing from the project page, which has a project and a title but
    /// no ripper session — the sheet is a fact about a scene, not about the
    /// editor that happened to be open when somebody asked for it.
    func buildContactSheet(project: DVDProject, title: HandBrakeTitle, group: ChapterGroup) {
        #if DEBUG
        _ = SceneContactSheet.selfTest
        #endif
        let key = Self.sheetKey(title: title.index, group: group)
        guard contactSheetProgress[key] == nil,
              let source = project.source ?? project.discs.compactMap(\.source).first
        else { return }
        contactSheetProgress[key] = 0
        log("Contact sheet: sampling \(SceneContactSheet.samples) frames from \(group.label)…")
        Task { [weak self] in
            do {
                let sheet = try await SceneContactSheet.build(
                    project: project, source: source.url, title: title, group: group
                ) { progress in
                    self?.contactSheetProgress[key] = progress
                }
                await MainActor.run {
                    self?.contactSheetProgress[key] = nil
                    self?.log("Contact sheet → Screens/\(sheet.lastPathComponent)")
                    self?.logProjectEvent(project.folderURL,
                                          "Contact sheet for \(group.label): \(sheet.lastPathComponent)")
                    if let project = self?.projects.first(where: { $0.folderURL == project.folderURL }) {
                        self?.refreshProject(project)
                    }
                }
            } catch {
                await MainActor.run {
                    self?.contactSheetProgress[key] = nil
                    self?.log("Contact sheet failed: \(error.localizedDescription)", level: .warning)
                }
            }
        }
    }

    /// True while a whole-project contact-sheet pass is running.
    var contactSheetSyncing: Set<URL> = []

    /// Make Screens/ agree with the scene plan: a sheet for every scene that
    /// hasn't got one, and no sheets for scenes that no longer exist.
    ///
    /// Contact sheets are DERIVED, so they are not a list with items you add
    /// and remove — they are whatever the plan currently says. Rebuilding the
    /// whole set on request is the only version of that which stays true after
    /// a scene is deleted, and it costs nothing for the ones already there.
    ///
    /// Removals go to the recycle bin, per this app's standing rule about the
    /// user's files: a sheet is cheap to remake, but "cheap to remake" has
    /// never been a reason to delete something outright here.
    func syncContactSheets(for project: DVDProject) {
        guard !contactSheetSyncing.contains(project.folderURL) else { return }
        let saved = TitleScenes.allSaved(in: project)
        guard !saved.isEmpty else {
            log("Contact sheets: \(project.title) has no scenes marked yet")
            return
        }
        contactSheetSyncing.insert(project.folderURL)
        let folder = project.folderURL
        log("Contact sheets: \(project.title) — \(saved.count) scene(s)")
        Task { [weak self] in
            var wanted: Set<URL> = []
            var made = 0
            for entry in saved {
                guard let source = entry.disc.source else { continue }
                let destination = SceneContactSheet.url(project: entry.disc,
                                                        title: entry.title.index,
                                                        group: entry.scene.group)
                // WANTED first, and for every scene. An extra's sheet is not
                // built automatically, but a sheet that already exists is one
                // somebody asked for by hand — and anything not in `wanted` is
                // binned below. Skipping before this insert meant every
                // existing BTS and interview sheet was recycled on the next
                // sync, and hard-deleted 30 days later.
                wanted.insert(destination)
                if FileManager.default.fileExists(atPath: destination.path) { continue }
                // Feature scenes only. A contact sheet is a disc pass and a
                // dozen decodes, and nobody scans a grid of frames to decide
                // which trailer to watch.
                guard !entry.scene.isExtra else { continue }
                _ = try? await SceneContactSheet.build(project: entry.disc, source: source.url,
                                                       title: entry.title,
                                                       group: entry.scene.group) { _ in }
                if FileManager.default.fileExists(atPath: destination.path) { made += 1 }
            }
            // Anything shaped like one of ours that no scene asks for anymore.
            // Named-suffix matched on purpose: catalog.sh leaves its own
            // images in Screens/, and a sync must not reach past its own work.
            let stale = FileTreeView.children(of: project.screensFolder)
                .filter { $0.lastPathComponent.hasSuffix(" contact.jpg") }
                .filter { !wanted.contains($0) }
            let root = await MainActor.run { self?.libraryRoot(for: folder) } ?? nil
            var retired = 0
            for sheet in stale {
                guard let root else { break }
                if RecycleBin.bin(sheet, project: folder, libraryRoot: root).entry != nil {
                    retired += 1
                }
            }
            await MainActor.run {
                self?.contactSheetSyncing.remove(folder)
                self?.log("Contact sheets: \(made) built, \(retired) retired"
                          + (retired == 0 ? "" : " to the recycle bin"))
                self?.logProjectEvent(folder,
                                      "Contact sheets synced: \(made) built, \(retired) retired")
                if let refreshed = self?.projects.first(where: { $0.folderURL == folder }) {
                    self?.refreshProject(refreshed)
                }
            }
        }
    }

    /// Slideshow titles (photo-gallery discs): pull every unique still so the
    /// user can pick which to keep — black frames get unchecked by eye.
    func extractSlideshowPhotos(for session: ChapterRipSession) {
        guard session.slideshowState != .extracting,
              let source = session.project.source ?? session.project.discs.compactMap(\.source).first
        else { return }
        session.slideshowState = .extracting
        let title = session.title
        log("Slideshow: extracting unique frames from title \(title.index)…")
        Task { [weak self] in
            do {
                let frames = try await ChapterThumbnailService().slideshowFrames(
                    source: source.url, titleIndex: title.index, duration: title.duration)
                await MainActor.run {
                    session.slideshowFrames = frames
                    session.slideshowSelection = Set(frames)
                    session.slideshowState = .ready
                    self?.log("Slideshow: \(frames.count) unique frame(s) found")
                }
            } catch {
                await MainActor.run {
                    session.slideshowState = .idle
                    self?.log("Slideshow extraction failed: \(error.localizedDescription)", level: .warning)
                }
            }
        }
    }

    /// Copy the kept frames into <project>/Screens as
    /// "{Title} - Photo NN.jpg" (numbered over the kept set).
    func saveSlideshowPhotos(for session: ChapterRipSession) {
        let selected = session.slideshowFrames.filter { session.slideshowSelection.contains($0) }
        guard !selected.isEmpty else { return }
        let screens = session.project.folderURL.appendingPathComponent("Screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: screens, withIntermediateDirectories: true)
        var saved = 0
        for (index, frame) in selected.enumerated() {
            let name = "\(session.project.title) - Photo \(String(format: "%02d", index + 1)).jpg"
            let dest = screens.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.copyItem(at: frame, to: dest)) != nil { saved += 1 }
        }
        log("Slideshow: saved \(saved) photo(s) to Screens/")
        logProjectEvent(session.project.folderURL,
                        "Extracted \(saved) slideshow photo(s) from title \(session.title.index)")
        session.slideshowFrames = []
        session.slideshowSelection = []
        session.slideshowState = .idle
        if let current = projects.first(where: { $0.folderURL == session.project.folderURL }) {
            refreshProject(current)
        }
    }

    /// Flip-book playback of a chip: decode successive +1 s frames as fast as
    /// they arrive (cached frames pace to ~5 fps) until stopped, the chapter
    /// ends, or another chip starts playing. One chapter plays at a time.
    func togglePlayChapter(for session: ChapterRipSession, chapter: Int) {
        if session.playingChapter == chapter {
            session.playingChapter = nil
            return
        }
        guard let source = session.project.source ?? session.project.discs.compactMap(\.source).first
        else { return }
        session.playingChapter = chapter
        let title = session.title
        let duration = title.chapters.first { $0.index == chapter }?.duration ?? 0
        Task { @MainActor [weak self] in
            let service = ChapterThumbnailService()
            while session.playingChapter == chapter {
                let next = (session.scrubOffset[chapter] ?? 0) + 1
                guard Double(next) < duration else { break }
                if let cached = session.scrubFrames[chapter]?[next] {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard session.playingChapter == chapter else { break }
                    session.scrubFrames[chapter, default: [:]][next] = cached
                    session.scrubOffset[chapter] = next
                    continue
                }
                do {
                    let thumb = try await service.scrubFrame(
                        source: source.url, titleIndex: title.index,
                        chapter: chapter, offsetSeconds: next, chapterDuration: duration)
                    guard session.playingChapter == chapter else { break }
                    session.scrubFrames[chapter, default: [:]][next] = thumb
                    session.scrubOffset[chapter] = next
                } catch {
                    self?.log("Chip playback stopped: \(error.localizedDescription)", level: .warning)
                    break
                }
            }
            if session.playingChapter == chapter { session.playingChapter = nil }
        }
    }

    /// Queue ONE job for the whole session: the title rips once (lossless
    /// MakeMKV pass), then every chapter group is cut from that MKV with
    /// ffmpeg -c copy into <project>/Scenes, named per the library convention.
    // MARK: - Export queue
    //
    // Scenes are gathered across titles (and discs) before anything runs. A
    // rip is a long disc-bound job, so committing one the moment a title is
    // marked up means the machine is busy while you are still deciding — the
    // queue lets the whole batch be assembled first and started once.

    struct ExportQueueItem: Identifiable {
        let id = UUID()
        let projectTitle: String
        let projectFolder: URL
        let titleIndex: Int
        let sourceURL: URL
        let spec: ConversionJob.ChapterRipSpec
        var sceneCount: Int { spec.groups.count }
        /// "Misty Marsden, Nadia Frost" — who is in this batch.
        var performers: String {
            let names = spec.groups.map(\.baseName).compactMap {
                $0.components(separatedBy: " - ").first
            }
            return Array(Set(names)).sorted().joined(separator: ", ")
        }
    }

    var exportQueue: [ExportQueueItem] = []

    /// The queue panel down the right of the window. ON by default — not
    /// knowing whether the machine is working is the problem it solves.
    var showQueuePanel = true

    /// Everything ripped to MKV but with no MP4 yet, across the whole library.
    var mp4Backlog: [DVDProject] {
        projects.filter(\.awaitingExport)
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Play the disc IN THE APP at one title and chapter, so a boundary can be
    /// judged on moving video rather than a single decoded frame.
    ///
    /// This used to launch VLC.app, on the reasoning that the embedded player
    /// could not show an ISO. It can — the preview pane has played whole discs
    /// through libdvdnav for a while, and dvdnav's own `dvd://…#title:chapter`
    /// MRL takes the exact granularity the picker works in. Handing the disc to
    /// another application meant losing the window you were working in, to see
    /// a frame of the thing you were already looking at.
    /// `title: nil` opens the disc at its ROOT MENU rather than at a title.
    /// The player builds a bare `dvd://<path>` for that, which is what puts
    /// libdvdnav in charge — menus draw, and clicks reach them. Any `#title`
    /// suffix jumps straight past the menu to the video.
    func playDisc(project: DVDProject, title: Int? = nil, chapter: Int? = nil) {
        guard let source = project.source ?? project.discs.compactMap(\.source).first else {
            log("Preview: no disc in \(project.title)", level: .warning)
            return
        }
        previewDiscTitle = title
        previewDiscChapter = chapter
        previewFile = source.url
        log("Preview: \(project.title) "
            + (title.map { "title \($0)" + (chapter.map { ", chapter \($0)" } ?? "") } ?? "DVD menu"))
    }

    /// The whole title, from its start.
    func previewTitle(project: DVDProject, title: Int) {
        playDisc(project: project, title: title)
    }

    /// Stop counting a project as owing an MP4 — or start again.
    ///
    /// Deliberately does NOT touch the masters. The backlog is a question
    /// asked of the disk ("MKVs with no MP4 beside them"), so the only honest
    /// way to take something off it, short of encoding or deleting, is to
    /// record that you meant it. `nil` toggles.
    func setEncodeDismissed(_ project: DVDProject, _ dismissed: Bool? = nil) {
        let marker = project.encodeDismissedMarker
        let legacy = project.legacyEncodeDismissedMarker
        let want = dismissed ?? !project.encodeDismissed
        defer {
            EncodeDismissMarker.forget(marker)
            EncodeDismissMarker.forget(legacy)
        }
        do {
            if want {
                try FileManager.default.createDirectory(
                    at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: marker)
                log("Encode backlog: dismissed \(project.title) — masters left untouched")
            } else {
                try? FileManager.default.removeItem(at: marker)
                log("Encode backlog: \(project.title) is owed an MP4 again")
            }
            // Either way the dotfile at the root goes: setting moves it into
            // Metadata/, clearing removes it. Touching it only when the user
            // changes this decision means no sweep over the library.
            try? FileManager.default.removeItem(at: legacy)
            logProjectEvent(project.folderURL,
                            want ? "Dismissed from the encode backlog" : "Returned to the encode backlog")
            refreshProject(project)
        } catch {
            log("Could not update the encode marker for \(project.title): \(error.localizedDescription)",
                level: .error)
        }
    }

    /// Dismiss everything currently waiting. Same caveat: nothing is deleted.
    @discardableResult
    func dismissEncodeBacklog() -> Int {
        let waiting = mp4Backlog
        for project in waiting { setEncodeDismissed(project, true) }
        if !waiting.isEmpty {
            log("Encode backlog: dismissed \(waiting.count) project(s); no files were removed")
        }
        return waiting.count
    }

    /// Queue the entire backlog. One job per master, drained one at a time —
    /// this is a long grind on real hardware, not a fire-and-forget hand-off.
    func encodeBacklog() {
        let waiting = mp4Backlog
        guard !waiting.isEmpty else { return }
        log("MP4: queueing \(waiting.count) project(s) from the backlog")
        for project in waiting { encodeToMP4(project) }
    }

    /// Add this session's scenes to the queue. Re-queuing the same title
    /// replaces its entry rather than stacking a second copy of it.
    func enqueueExport(_ session: ChapterRipSession) {
        guard let (source, spec) = chapterRipSpec(for: session) else { return }
        let item = ExportQueueItem(projectTitle: session.project.title,
                                   projectFolder: session.project.folderURL,
                                   titleIndex: session.title.index,
                                   sourceURL: source,
                                   spec: spec)
        exportQueue.removeAll { $0.projectFolder == item.projectFolder && $0.titleIndex == item.titleIndex }
        exportQueue.append(item)
        session.saveChoices()
        log("Export queue: \(session.project.title) title \(session.title.index) — \(spec.groups.count) scene(s); \(exportQueue.count) title(s) queued")
        logProjectEvent(session.project.folderURL,
                        "Queued \(spec.groups.count) scene(s) from title \(session.title.index) for export")
    }

    func removeFromExportQueue(_ id: ExportQueueItem.ID) {
        exportQueue.removeAll { $0.id == id }
    }

    /// Save the scene plan and close the Ripper, without ripping anything.
    ///
    /// The boundaries are already on disk — every click autosaves — so this
    /// writes nothing new. What it adds is a decision point: a scene you have
    /// finished defining is a scene of this DVD whether or not a file exists
    /// for it yet, and the project page lists it from here on, marked for what
    /// it currently is (on the disc, a master, or a finished MP4).
    func saveScenePlan(_ session: ChapterRipSession) {
        let count = session.groups.count
        session.saveChoices()
        log("Saved \(count) scene\(count == 1 ? "" : "s") for \(session.project.title) "
            + "title \(session.title.index) — nothing ripped")
        logProjectEvent(session.project.folderURL,
                        "Saved a \(count)-scene plan for title \(session.title.index)")
        activeChapterSession = nil
        refreshProject(session.project)
    }

    /// Turn the whole queue into jobs and start it. One job per title — the
    /// disc is still read once per title, however many scenes come out.
    func startExportQueue() {
        guard !exportQueue.isEmpty else { return }
        for item in exportQueue {
            let job = ConversionJob(sourceURL: item.sourceURL)
            job.chapterSpec = item.spec
            jobs.insert(job, at: 0)
        }
        log("Export queue: started \(exportQueue.count) title(s), \(exportQueue.reduce(0) { $0 + $1.sceneCount }) scene(s)")
        exportQueue.removeAll()
        activeChapterSession = nil
        if !isProcessing { processQueue() }
    }

    /// The spec a session would rip — shared by the queue and the old
    /// straight-to-jobs path.
    private func chapterRipSpec(for session: ChapterRipSession) -> (URL, ConversionJob.ChapterRipSpec)? {
        guard let source = session.project.source ?? session.project.discs.compactMap(\.source).first else { return nil }
        let groups = session.groups
        guard !groups.isEmpty else { return nil }

        // Two BTS runs on one disc would otherwise land on the same filename
        // and the second would overwrite the first.
        var usedLabels: [String: Int] = [:]
        let specGroups = groups.map { group -> ConversionJob.ChapterRipSpec.Group in
            var nth = 1
            if let label = group.category?.label {
                nth = (usedLabels[label] ?? 0) + 1
                usedLabels[label] = nth
            }
            return ConversionJob.ChapterRipSpec.Group(
                chapters: group.range,
                baseName: group.outputBaseName(title: session.project.title,
                                               year: session.project.year, nth: nth,
                                               unit: session.titleCategory.unit))
        }

        return (source.url, .init(
            titleIndex: session.title.index,
            titleDuration: session.title.duration,
            titleChapterCount: session.title.chapters.count,
            chapterDurations: session.title.chapters.map(\.duration),
            groups: specGroups,
            outputDirectory: session.project.masterFolder,
            jobLabel: "\(session.project.title) — \(groups.count) scene\(groups.count == 1 ? "" : "s")"
        ))
    }

    /// Scrub flow: rip the WHOLE title as one lossless MKV, then auto-open it
    /// in the Scene Marker Editor (markers pre-seeded from its chapters) for
    /// frame-accurate boundary review before splitting. The encrypted ISO
    /// can't be scrubbed directly — the 1-minute rip is what makes preview
    /// possible at all.
    func startFullTitleRip(_ session: ChapterRipSession) {
        guard let source = session.project.source ?? session.project.discs.compactMap(\.source).first else { return }
        var base = session.project.title
        if let year = session.project.year { base += " (\(year))" }
        base = base.replacingOccurrences(of: "/", with: "-")

        let job = ConversionJob(sourceURL: source.url)
        job.chapterSpec = .init(
            titleIndex: session.title.index,
            titleDuration: session.title.duration,
            titleChapterCount: session.title.chapters.count,
            chapterDurations: session.title.chapters.map(\.duration),
            groups: [.init(chapters: 1...max(session.title.chapters.count, 1), baseName: base)],
            outputDirectory: session.project.masterFolder,
            jobLabel: "\(session.project.title) — full title for scrubbing",
            openInEditor: true
        )
        jobs.insert(job, at: 0)
        log("Queued full-title MKV rip for scrubbing: \(session.project.title)")
        logProjectEvent(session.project.folderURL,
                        "Queued full-title MKV rip (scrub flow) — title \(session.title.index)")
        activeChapterSession = nil
        if settings.autoStartOnDrop && !isProcessing {
            processQueue()
        }
    }

    // MARK: - Job Management

    func addJob(from url: URL) {
        let job = ConversionJob(sourceURL: url)
        jobs.insert(job, at: 0)
        log("Added: \(job.displayName)")

        if settings.autoStartOnDrop && !isProcessing {
            processQueue()
        }
    }

    func removeJob(_ job: ConversionJob) {
        if job.status == .running {
            cancelJob(job)
        }
        jobs.removeAll { $0.id == job.id }
    }

    func cancelJob(_ job: ConversionJob) {
        // An organize does not run on `currentTask` — it runs on the organize
        // worker — so cancelling the task here marked the job cancelled and
        // left the scrapers running underneath.
        if job.jobType == .organize {
            cancelOrganize(job.sourceURL)
            return
        }
        // A paused tool ignores SIGINT — it is stopped. Wake it first or
        // "Cancel" leaves a suspended HandBrake holding the file forever.
        if RunningTool.isPaused { RunningTool.resume() }
        currentTask?.cancel()
        job.status = .cancelled
        job.currentMessage = "Cancelled by user"
        log("Cancelled: \(job.displayName)", level: .warning)
        isProcessing = false
        stopStallTimer()
    }

    /// Is the running tool suspended right now? Read by the menu so it offers
    /// the verb that applies rather than both.
    var isJobPaused: Bool { RunningTool.isPaused }
    var canPauseJob: Bool { RunningTool.isRunning }

    /// Stop the clock without giving up the work.
    ///
    /// SIGSTOP, so the encode keeps its memory, its open files and its place —
    /// this is a pause, not a cancel that would have to start the disc read or
    /// the encode over. The stall timer is stopped with it: a deliberately
    /// paused job is not a stuck one, and thirty minutes later the timeout
    /// would have "rescued" it by killing it.
    func pauseCurrentJob() {
        guard RunningTool.pause() else {
            log("Pause: nothing is running to pause", level: .warning)
            return
        }
        stopStallTimer()
        pausedAt = Date()
        log("Paused. The file and the progress are held — Resume picks it up.")
    }

    func resumeCurrentJob() {
        guard RunningTool.resume() else {
            log("Resume: nothing is paused", level: .warning)
            return
        }
        let held = pausedAt.map { Int(Date().timeIntervalSince($0)) }
        pausedAt = nil
        startStallTimer()
        log("Resumed" + (held.map { " after \($0)s" } ?? "") + ".")
    }

    /// When the current pause started, so the log can say how long it was held
    /// and the stall timer restarts from now rather than from before it.
    private(set) var pausedAt: Date?

    func clearCompleted() {
        jobs.removeAll { $0.status == .completed || $0.status == .failed || $0.status == .cancelled }
    }

    /// Everything waiting: jobs not yet started, plus the rips gathered in
    /// Export Scenes but never launched.
    var hasClearableQueue: Bool {
        jobs.contains { $0.status == .queued } || !exportQueue.isEmpty
    }

    /// Drop the waiting work and leave anything already running alone. Killing
    /// a rip halfway through is a different decision from emptying a list —
    /// it abandons disc reads already paid for — so it keeps its own Cancel on
    /// the running job rather than riding along with this.
    func clearQueue() {
        let waiting = jobs.filter { $0.status == .queued }.count
        let gathered = exportQueue.count
        guard waiting + gathered > 0 else { return }
        jobs.removeAll { $0.status == .queued }
        exportQueue.removeAll()
        log("Queue cleared: \(waiting) job(s) waiting, \(gathered) gathered rip(s)"
            + (isProcessing ? " — the running job was left alone" : ""))
    }

    func rerunJob(_ job: ConversionJob) async {
        job.status = .queued
        job.currentStage = .queued
        job.progress = 0
        job.currentMessage = nil
        job.errorMessage = nil
        job.logEntries.removeAll()

        // Move to top
        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs.remove(at: idx)
            jobs.insert(job, at: 0)
        }

        if !isProcessing {
            processQueue()
        }
    }

    // MARK: - File Picker

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Select ISO Files or VIDEO_TS Folders"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]

        if panel.runModal() == .OK {
            for url in panel.urls {
                addJob(from: url)
            }
        }
    }

    // MARK: - Scene Split (standalone)

    /// File picker that opens the scene marker editor (manual marking + IAFD metadata).
    /// The old auto-detect flow (startSceneSplit) is kept as a legacy fallback.
    func showSceneSplitPanel() {
        let panel = NSOpenPanel()
        panel.title = "Select Video to Mark Scenes"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            .mpeg4Movie,
            .movie,
            .video,
            .init(filenameExtension: "mkv")!,
            .init(filenameExtension: "avi")!,
            .init(filenameExtension: "mpg")!,
            .init(filenameExtension: "vob")!,
        ]

        if panel.runModal() == .OK, let url = panel.url {
            openSceneEditor(url: url)
        }
    }

    // MARK: - Scene Marker Editor

    /// Opens the scene marker editor for a video file. This replaces the automatic
    /// scene detection flow — the user manually marks scene boundaries, optionally
    /// enriched with metadata (title, year, performers) from the scrapers.
    func openSceneEditor(url: URL) {
        let session = SceneMarkerSession(videoURL: url)
        // Saved metadata.md in the project folder seeds titles/performers so
        // IAFD lookups survive across sessions.
        let projectFolder = ProjectMetadataService.projectFolder(forVideo: url)
        if let saved = ProjectMetadataService.read(projectFolder: projectFolder) {
            session.applyMetadata(saved)
            log("Loaded metadata.md: \(saved.title) — \(saved.scenes.count) scene(s)")
        }
        activeMarkerSession = session
        log("Opened scene editor: \(url.lastPathComponent)")
    }

    /// Split a video at manually-placed marker positions using ffmpeg -c copy.
    /// Each segment is named using IAFD metadata if available.
    /// Format: {title} ({year}) - {performer} - Scene N, {fps}, {resolution}.{ext}
    @MainActor
    func splitWithMarkers(session: SceneMarkerSession) async {
        guard !session.segments.isEmpty else { return }

        session.isSplitting = true
        session.splitProgress = 0
        session.splitMessage = "Starting split..."
        startLogFile(for: "split_\(session.videoURL.deletingPathExtension().lastPathComponent)")

        let ffmpeg: FFmpegService
        do {
            ffmpeg = try FFmpegService()
        } catch {
            ffmpeg = FFmpegService(ffmpegPath: "/opt/homebrew/bin/ffmpeg", ffprobePath: "/opt/homebrew/bin/ffprobe")
        }

        let ext = session.videoURL.pathExtension.isEmpty ? "mp4" : session.videoURL.pathExtension
        // A video that already lives in a project's Scenes/ (or legacy
        // Exported/) splits in place — library convention. Anything else goes
        // to the configured output directory as before.
        let parent = session.videoURL.deletingLastPathComponent()
        let outputDir = ["scenes", "exported"].contains(parent.lastPathComponent.lowercased())
            ? parent
            : settings.outputDirectory
                .appendingPathComponent("\(session.metadata?.title ?? session.videoURL.deletingPathExtension().lastPathComponent)_scenes")

        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

            // Source chapters (from the ripped MP4) so each exported clip can carry a
            // chapter track re-based to its own timeline. Empty for manual-marker videos.
            let sourceChapters = (try? await ffmpeg.probeChapters(file: session.videoURL)) ?? []

            let ranges = session.exportRanges
            log("Splitting \(ranges.count) clip(s) → \(outputDir.path)")

            for (idx, segment) in ranges.enumerated() {
                let filename = session.filename(for: segment.marker, extension: ext)
                let outputPath = outputDir.appendingPathComponent(filename)

                session.splitProgress = Double(idx) / Double(ranges.count)
                session.splitMessage = "Splitting \(idx + 1)/\(ranges.count): \(filename)"

                // ponytail: chapters written via a temp ffmetadata file passed as a
                // second input; skipped entirely when the source has no chapters.
                // Include chapters that start inside the segment OR span into it from
                // before (writeChapterMetadata clamps those to the clip's timeline).
                let contained = sourceChapters.filter { $0.end > segment.start && $0.start < segment.end - 0.001 }
                var metadataURL: URL?
                defer { if let m = metadataURL { try? FileManager.default.removeItem(at: m) } }
                if !contained.isEmpty {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("chapters_\(UUID().uuidString).txt")
                    try Self.writeChapterMetadata(contained, segmentStart: segment.start, segmentEnd: segment.end, to: url)
                    metadataURL = url
                }

                var args = ["-i", session.videoURL.path]
                if let m = metadataURL { args += ["-i", m.path] }
                if segment.start > 0 {
                    args += ["-ss", String(format: "%.3f", segment.start)]
                }
                let duration = segment.end - segment.start
                if duration > 0 && segment.end < session.duration {
                    args += ["-t", String(format: "%.3f", duration)]
                }
                if metadataURL != nil {
                    args += ["-map_metadata", "1", "-map_chapters", "1"]
                }
                // Stage, verify, then move. Writing straight to outputPath meant
                // an interrupted split (crash, SMB drop, power) left a partial
                // file sitting at the real name, indistinguishable from a
                // finished scene — and this is the primary flow for video files.
                let staging = outputPath.deletingLastPathComponent()
                    .appendingPathComponent(".part." + outputPath.lastPathComponent)
                try? FileManager.default.removeItem(at: staging)
                args += ["-c", "copy", "-y", staging.path]

                try await ffmpeg.runFFmpegWithProgress(arguments: args) { _ in }
                let cutSize = (try? FileManager.default.attributesOfItem(
                    atPath: staging.path)[.size] as? Int) ?? 0
                guard cutSize > 100_000 else {
                    try? FileManager.default.removeItem(at: staging)
                    try? FileManager.default.removeItem(at: AppleDouble.sidecar(of: staging))
                    throw FFmpegError.processFailed(
                        0, "\(filename): cut produced \(cutSize) bytes")
                }
                // Clear the staging sidecar before renaming — "._.part.…"
                // does not travel with the move and would be orphaned.
                AppleDouble.strip(staging)
                clearForReplacement(outputPath)
                try FileManager.default.moveItem(at: staging, to: outputPath)
                AppleDouble.strip(outputPath)
                log("  Wrote: \(filename)")
            }

            session.splitProgress = 1.0
            session.splitMessage = "Complete! \(ranges.count) clips saved."
            log("Split complete → \(outputDir.path)")

            sendNotification(
                title: "Scene Split Complete",
                body: "\(session.metadata?.title ?? session.videoURL.lastPathComponent): \(ranges.count) clips"
            )

        } catch {
            session.splitMessage = "Error: \(error.localizedDescription)"
            log("Split error: \(error.localizedDescription)", level: .error)
        }

        session.isSplitting = false
        closeLogFile()
    }

    // MARK: - Scene Split (standalone, legacy auto-detection)

    func startSceneSplit(url: URL) {
        let job = ConversionJob(sourceURL: url)
        job.currentMessage = "Scene split"
        jobs.insert(job, at: 0)
        log("Scene split: \(url.lastPathComponent)")

        Task { @MainActor in
            await runSceneSplit(job: job)
        }
    }

    @MainActor
    private func runSceneSplit(job: ConversionJob) async {
        job.status = .running
        isProcessing = true
        startStallTimer()
        startLogFile(for: "split_\(job.displayName)")

        let ffmpeg: FFmpegService
        do {
            ffmpeg = try FFmpegService()
        } catch {
            ffmpeg = FFmpegService(ffmpegPath: "/opt/homebrew/bin/ffmpeg", ffprobePath: "/opt/homebrew/bin/ffprobe")
        }

        let sceneDetector = SceneDetector(ffmpeg: ffmpeg)

        do {
            // Step 1: Probe
            updateJob(job, stage: .detecting, progress: 0.02, message: "Probing video...")
            let probe = try await ffmpeg.probe(file: job.sourceURL)
            let duration = probe.format.durationSeconds
            log("Video: \(Int(duration / 60))m, \(job.sourceURL.lastPathComponent)")
            touchActivity()

            // Step 2: Detect scenes
            updateJob(job, stage: .detecting, progress: 0.05, message: "Detecting scenes...")
            let input = ConcatInput(inputURL: job.sourceURL, concatListFile: nil, isSingleFile: true)

            let sceneMap = try await sceneDetector.detectScenes(
                input: input,
                titleNumber: 1
            ) { [weak self] scanProgress in
                Task { @MainActor in
                    guard let self else { return }
                    self.touchActivity()
                    self.updateJob(job, stage: .detecting, progress: 0.05 + scanProgress * 0.45,
                                   message: "Scanning — \(Int(scanProgress * 100))%")
                }
            }

            log("Found \(sceneMap.scenes.count) scene(s)")
            for scene in sceneMap.scenes {
                let startMin = Int(scene.startTime / 60)
                let startSec = Int(scene.startTime) % 60
                let label = scene.endTime.isInfinite ? "→ end" : "→ \(Int(scene.endTime / 60)):\(String(format: "%02d", Int(scene.endTime) % 60))"
                log("  Scene \(scene.sceneNumber): \(startMin):\(String(format: "%02d", startSec)) \(label)")
            }

            // Step 3: Split into clips
            updateJob(job, stage: .encoding, progress: 0.50, message: "Splitting into clips...")

            let outputDir = settings.outputDirectory
                .appendingPathComponent("\(job.displayName)_scenes")
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

            let splitStart = Date()

            for (idx, scene) in sceneMap.scenes.enumerated() {
                try Task.checkCancellation()
                touchActivity()

                let clipName = String(format: "%@_Scene_%02d.mp4", job.displayName, scene.sceneNumber)
                let outputPath = outputDir.appendingPathComponent(clipName)

                var args = ["-i", job.sourceURL.path]
                if scene.startTime > 0 {
                    args += ["-ss", String(format: "%.3f", scene.startTime)]
                }
                if !scene.endTime.isInfinite {
                    args += ["-t", String(format: "%.3f", scene.endTime - scene.startTime)]
                }
                args += ["-c", "copy", "-y", outputPath.path]

                let sceneProgress = Double(idx) / Double(sceneMap.scenes.count)
                let elapsed = Date().timeIntervalSince(splitStart)
                let eta: String
                if sceneProgress > 0.05 {
                    let remaining = (elapsed / sceneProgress) - elapsed
                    eta = remaining > 60 ? "\(Int(remaining / 60))m left" : "\(Int(remaining))s left"
                } else {
                    eta = ""
                }

                updateJob(job, stage: .encoding, progress: 0.50 + sceneProgress * 0.45,
                          message: "Splitting clip \(idx + 1)/\(sceneMap.scenes.count) \(eta)")

                try await ffmpeg.runFFmpegWithProgress(arguments: args) { [weak self] _ in
                    Task { @MainActor in self?.touchActivity() }
                }
            }

            let splitDuration = Int(Date().timeIntervalSince(splitStart))
            log("Split \(sceneMap.scenes.count) clips in \(splitDuration)s → \(outputDir.path)")

            updateJob(job, stage: .complete, progress: 1.0, message: "Complete!")
            job.status = .completed
            // Work changed the folder, so the page's file snapshot is a
            // description of the world before it. Cheap to retake, and a
            // stale one hides the file the job just produced.
            ProjectSnapshot.invalidateAll()

            sendNotification(title: "Scene Split Complete",
                           body: "\(job.displayName): \(sceneMap.scenes.count) clips")

        } catch is CancellationError {
            job.status = .cancelled
            log("Cancelled", level: .warning)
        } catch {
            job.status = .failed
            job.errorMessage = error.localizedDescription
            log("Error: \(error.localizedDescription)", level: .error)
        }

        isProcessing = false
        stopStallTimer()
        closeLogFile()
    }

    // MARK: - Dependency Check

    func checkDependencies() {
        guard !hasCheckedDependencies else { return }
        hasCheckedDependencies = true

        startLogFile(for: nil)
        log("Checking dependencies...")

        // FFmpeg
        let ffmpegStatus = checkBinary("ffmpeg")
        dependencies.append(ffmpegStatus)

        // FFprobe
        let ffprobeStatus = checkBinary("ffprobe")
        dependencies.append(ffprobeStatus)

        // HandBrakeCLI (DVD rip engine — reads encrypted ISOs via libdvdcss)
        let handBrakeStatus = checkBinary("HandBrakeCLI")
        dependencies.append(handBrakeStatus)
        if !handBrakeStatus.isInstalled {
            log("HandBrakeCLI not found — install with: brew install handbrake", level: .error)
        }

        // lsdvd (DVD title discovery — same as Handbrake)
        let lsdvdStatus = checkBinary("lsdvd")
        dependencies.append(lsdvdStatus)

        // makemkvcon (lossless MKV chapter rips — lives inside MakeMKV.app)
        let makemkvStatus = checkBinary("makemkvcon",
                                        extraPaths: ["/Applications/MakeMKV.app/Contents/MacOS/makemkvcon"])
        dependencies.append(makemkvStatus)
        if !makemkvStatus.isInstalled {
            log("makemkvcon not found — install MakeMKV.app (free for DVDs) for lossless chapter rips", level: .warning)
        }

        // VapourSynth (vspipe)
        let vspipeStatus = checkBinary("vspipe")
        dependencies.append(vspipeStatus)

        // havsfunc + QTGMC (Python module)
        let qtgmcStatus = checkPythonImport(
            name: "QTGMC",
            script: "import havsfunc as haf; assert hasattr(haf, 'QTGMC'); print('ok')"
        )
        dependencies.append(qtgmcStatus)

        // ffms2 (VapourSynth source filter - native plugin)
        let ffms2Status = checkVSPlugin(name: "ffms2", namespace: "ffms2")
        dependencies.append(ffms2Status)

        // mvtools (native VapourSynth plugin)
        let mvtoolsStatus = checkVSPlugin(name: "mvtools", namespace: "mv")
        dependencies.append(mvtoolsStatus)

        // nnedi3 (native VapourSynth plugin)
        let nnedi3Status = checkVSPlugin(name: "nnedi3", namespace: "nnedi3")
        dependencies.append(nnedi3Status)

        // Log results
        log("")
        log("=== Dependency Status ===")
        for dep in dependencies {
            let icon = dep.isInstalled ? "\u{2705}" : "\u{274C}"
            let detail = dep.isInstalled ? (dep.path ?? "") : "NOT FOUND"
            let ver = dep.version.map { " (\($0))" } ?? ""
            log("\(icon) \(dep.name): \(detail)\(ver)", level: dep.isInstalled ? .info : .warning)
        }
        log("")

        if ffmpegReady {
            log("FFmpeg ready — basic conversion available")
        } else {
            log("FFmpeg not found — install with: brew install ffmpeg", level: .error)
        }

        if qtgmcReady {
            log("QTGMC ready — 59.94fps deinterlacing available")
        } else {
            log("QTGMC not available — install for best quality:", level: .warning)
            if !vspipeStatus.isInstalled {
                log("  brew install vapoursynth", level: .warning)
            }
            if !qtgmcStatus.isInstalled {
                log("  pip3 install --user --break-system-packages havsfunc==33 mvsfunc", level: .warning)
            }
            if !ffms2Status.isInstalled || !mvtoolsStatus.isInstalled || !nnedi3Status.isInstalled {
                log("  brew install p7zip  (if not installed)", level: .warning)
                log("  vsrepo update && vsrepo install ffms2 mvtools nnedi3 mvsfunc", level: .warning)
            }
            log("  Falling back to FFmpeg bwdif deinterlacing", level: .warning)
        }
        log("=========================")
    }

    private func checkBinary(_ name: String, extraPaths: [String] = []) -> DependencyStatus {
        // Check bundled first
        if let bundled = Bundle.main.url(forResource: name, withExtension: nil),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            let version = getBinaryVersion(bundled.path)
            return DependencyStatus(name: name, isInstalled: true, path: "bundled", version: version)
        }

        // Check system paths
        let searchPaths = extraPaths + [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ]

        for path in searchPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                let version = getBinaryVersion(path)
                return DependencyStatus(name: name, isInstalled: true, path: path, version: version)
            }
        }

        return DependencyStatus(name: name, isInstalled: false, path: nil, version: nil)
    }

    private func getBinaryVersion(_ path: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-version"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return nil }

            // Extract version from first line (e.g., "ffmpeg version 7.1 ..." or "vspipe R70")
            let firstLine = output.components(separatedBy: .newlines).first ?? ""
            // Try to find version pattern
            if let range = firstLine.range(of: #"(?:version\s+|R)[\d.]+"#, options: .regularExpression) {
                return String(firstLine[range])
            }
            // Return trimmed first line if short enough
            if firstLine.count < 60 { return firstLine.trimmingCharacters(in: .whitespaces) }
            return nil
        } catch {
            return nil
        }
    }

    /// Check a Python import (for havsfunc/QTGMC)
    private func checkPythonImport(name: String, script: String) -> DependencyStatus {
        let pythonPaths = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]

        for pythonPath in pythonPaths {
            guard FileManager.default.isExecutableFile(atPath: pythonPath) else { continue }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = ["-c", script]
            process.standardOutput = Pipe()
            process.standardError = Pipe()

            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    return DependencyStatus(name: name, isInstalled: true, path: pythonPath, version: nil)
                }
            } catch {
                continue
            }
        }

        return DependencyStatus(name: name, isInstalled: false, path: nil, version: nil)
    }

    /// Check a native VapourSynth plugin by namespace
    private func checkVSPlugin(name: String, namespace: String) -> DependencyStatus {
        let pythonPaths = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]

        let script = """
        import vapoursynth as vs
        core = vs.core
        found = any(p.namespace == '\(namespace)' for p in core.plugins())
        if not found:
            raise SystemExit(1)
        print('ok')
        """

        for pythonPath in pythonPaths {
            guard FileManager.default.isExecutableFile(atPath: pythonPath) else { continue }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = ["-c", script]
            process.standardOutput = Pipe()
            process.standardError = Pipe()

            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    return DependencyStatus(name: name, isInstalled: true, path: "VapourSynth plugin", version: nil)
                }
            } catch {
                continue
            }
        }

        return DependencyStatus(name: name, isInstalled: false, path: nil, version: nil)
    }

    // MARK: - Queue Processing

    func processQueue() {
        guard !isProcessing else { return }
        // Claim the flag BEFORE spawning the Task: the Task body runs later, so
        // setting it inside left a window where a burst of addJob calls (e.g.
        // 100 ISOs via open -a) each spawned its own drain loop → dozens of
        // concurrent encodes. The queue is strictly one job at a time.
        isProcessing = true

        currentTask = Task { @MainActor in
            while !Task.isCancelled, let nextJob = jobs.first(where: { $0.status == .queued }) {
                await runHandBrakePipeline(job: nextJob)
            }
            isProcessing = false
        }
    }

    // MARK: - MP4 Encode Pipeline (lossless master → shelf copy)

    /// Encode one MKV master to MP4 with the user's HandBrake preset.
    ///
    /// HandBrake treats a plain media file as title 1, so the same preset that
    /// rips discs works verbatim here — no second encoder configuration to keep
    /// in sync. Writes to a .part. file and moves it into place only on success,
    /// so an interrupted encode can never be mistaken for a finished scene by
    /// MP4EncodeService.pending().
    @MainActor
    private func runMP4Encode(job: ConversionJob) async {
        guard let spec = job.mp4Spec else { return }
        job.status = .running
        updateJob(job, stage: .encoding, progress: 0, message: "Encoding \(spec.label)…")
        touchActivity()

        let staging = spec.output.deletingLastPathComponent()
            .appendingPathComponent(".part." + spec.output.lastPathComponent)
        // A staging file gets its own "._.part.…" sidecar on SMB. Renaming or
        // deleting the staging file does NOT take the sidecar with it, so every
        // exit from here has to clear both or the share collects 4 KB of litter
        // per attempt.
        let discardStaging = {
            try? FileManager.default.removeItem(at: staging)
            try? FileManager.default.removeItem(at: AppleDouble.sidecar(of: staging))
        }
        discardStaging()

        do {
            let presetFile = URL(fileURLWithPath: settings.handBrakePresetFile)
            let presetName = settings.handBrakePresetName
            // A crop is chosen on the master and has to survive INTO the MP4,
            // or every encode quietly puts the black bars back and the control
            // was decoration. Read here, at the encode, rather than carried on
            // the job — the choice can change between queueing and running.
            let crop: SceneCrop? = {
                let root = Self.projectRoot(forSource: spec.input)
                let saved = SceneStore.record(project: root, file: spec.input).crop
                return (saved?.isEmpty == false) ? saved : nil
            }()
            if let argument = crop?.handBrakeArgument {
                log("MP4: cropping \(argument) (top:bottom:left:right)")
            }
            log("MP4: encoding \(spec.input.lastPathComponent) with preset \"\(presetName)\"")

            try await HandBrakeService().encode(
                input: spec.input,
                titleIndex: 1,
                presetFile: presetFile,
                presetName: presetName,
                output: staging,
                crop: crop
            ) { [weak self] pct in
                Task { @MainActor in
                    self?.updateJob(job, stage: .encoding, progress: pct,
                                    message: "Encoding \(spec.label) — \(Int(pct * 100))%")
                    self?.touchActivity()
                }
            }

            // Per repo convention: never trust the CLI's exit code alone. A
            // preset that silently produced nothing would otherwise "succeed".
            let size = (try? FileManager.default.attributesOfItem(
                atPath: staging.path)[.size] as? Int) ?? 0
            guard size > 1_000_000 else {
                throw HandBrakeError.encodeFailed(0, "output was \(size) bytes")
            }
            // Strip BEFORE the rename: this clears the xattr and deletes
            // "._.part.…", which the move would otherwise leave orphaned.
            AppleDouble.strip(staging)
            clearForReplacement(spec.output)
            try FileManager.default.moveItem(at: staging, to: spec.output)
            AppleDouble.strip(spec.output)

            job.rippedOutputs = [spec.output]
            updateJob(job, stage: .complete, progress: 1.0, message: "Complete!")
            job.status = .completed
            // Work changed the folder, so the page's file snapshot is a
            // description of the world before it. Cheap to retake, and a
            // stale one hides the file the job just produced.
            ProjectSnapshot.invalidateAll()
            log("MP4: wrote \(spec.output.lastPathComponent) "
                + "(\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))")
            logProjectEvent(spec.projectFolder, "Encoded \(spec.output.lastPathComponent)")
            // Encodes run unattended for a long time; every other pipeline
            // notifies on completion and this one didn't.
            sendNotification(title: "MP4 Encode Complete", body: spec.label)
            if let project = projects.first(where: { $0.folderURL == spec.projectFolder }) {
                // The master has produced its deliverable. Move it to the bin
                // — a MOVE, restorable for 30 days — rather than leaving 4-8 GB
                // of finished intermediate on the NAS forever.
                binMasterIfFinished(spec.input, project: project)
                refreshProject(project)
            }
        } catch is CancellationError {
            discardStaging()
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            log("Cancelled: \(job.displayName)", level: .warning)
        } catch HandBrakeError.cancelled {
            discardStaging()
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            log("Cancelled: \(job.displayName)", level: .warning)
        } catch {
            discardStaging()
            job.status = .failed
            job.errorMessage = error.localizedDescription
            updateJob(job, stage: .encoding, progress: job.progress, message: "Failed")
            log("MP4: \(spec.label) — \(error.localizedDescription)", level: .error)
        }
    }

    // MARK: - HandBrake Pipeline (DVD → MP4 with chapter markers)

    // Rips every title from the ISO (or VIDEO_TS folder) with HandBrakeCLI using the
    // user's imported preset. Reads the original encrypted ISO directly — no mount,
    // no decrypted intermediates. Output MP4s carry the DVD's chapter markers, which
    // the scene marker editor reads back for chapter-range exports.
    @MainActor
    private func runHandBrakePipeline(job: ConversionJob) async {
        if job.chapterSpec != nil {
            await runChapterRip(job: job)
            return
        }
        if job.mp4Spec != nil {
            await runMP4Encode(job: job)
            return
        }
        if job.masterSpec != nil {
            await runMasterRip(job: job)
            return
        }
        job.status = .running
        job.rippedOutputs.removeAll()
        startStallTimer()
        startLogFile(for: job.displayName)

        do {
            let handBrake = try HandBrakeService()
            let presetFile = URL(fileURLWithPath: settings.handBrakePresetFile)
            let presetName = settings.handBrakePresetName

            // STAGE 1: Scan disc for titles + chapters
            updateJob(job, stage: .extracting, progress: 0.01, message: "Scanning disc...")
            var scan = try await handBrake.scan(input: job.sourceURL)
            touchActivity()

            // Roles decide what gets ripped, not a hidden duration cut-off —
            // and every title the rip passes over says so, with its reason.
            // Human overrides written in the project's own record win.
            let projectFolder = Self.projectRoot(forSource: job.sourceURL)
            let discSource = DVDSource(kind: job.isISO ? .iso : .videoTSFolder, url: job.sourceURL)
            scan.roles = DiscScanStore.load(project: projectFolder, source: discSource)?.roles ?? [:]
            let roles = scan.effectiveRoles
            let titles = scan.ripworthyTitles
            log("Found \(scan.titles.count) title(s) (main feature: title \(scan.mainFeature))")
            for title in scan.titles {
                let choice = roles[title.index]
                let mins = Int(title.duration / 60)
                let secs = Int(title.duration) % 60
                let skipped = choice?.role == .junk ? "  SKIPPED — \(choice?.reason ?? "junk")" : ""
                log("  Title \(title.index) [\(choice?.role.label ?? "?")]: "
                    + "\(mins)m\(secs)s, \(title.chapters.count) chapter(s)\(skipped)")
            }
            guard !titles.isEmpty else {
                throw HandBrakeError.scanFailed("every title on this disc is marked Junk")
            }

            // STAGE 2: Encode every title with the imported preset
            log("Encoding with preset \"\(presetName)\" (single pass, CFR)")
            // Rips land in <project>/Scenes (organize-dvd-collection layout).
            let outputDir = Self.projectRoot(forSource: job.sourceURL).appendingPathComponent("Scenes")
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

            let totalDuration = titles.reduce(0.0) { $0 + $1.duration }
            let encodeStart = Date()
            var completedDuration = 0.0

            for (idx, title) in titles.enumerated() {
                try Task.checkCancellation()
                touchActivity()

                let outName = titles.count == 1
                    ? "\(job.displayName).mp4"
                    : "\(job.displayName) - Title \(String(format: "%02d", title.index)).mp4"
                let outURL = outputDir.appendingPathComponent(outName)

                let doneDuration = completedDuration
                try await handBrake.encode(
                    input: job.sourceURL,
                    titleIndex: title.index,
                    presetFile: presetFile,
                    presetName: presetName,
                    output: outURL
                ) { [weak self] titleProgress in
                    Task { @MainActor in
                        guard let self else { return }
                        self.touchActivity()

                        let encodeProgress = (doneDuration + titleProgress * title.duration) / totalDuration
                        let elapsed = Date().timeIntervalSince(encodeStart)
                        let eta: String
                        if encodeProgress > 0.01 {
                            let remaining = elapsed / encodeProgress - elapsed
                            if remaining > 3600 {
                                eta = String(format: "%.1fh left", remaining / 3600)
                            } else if remaining > 60 {
                                eta = "\(Int(remaining / 60))m left"
                            } else {
                                eta = "\(Int(remaining))s left"
                            }
                        } else {
                            eta = "calculating..."
                        }

                        self.updateJob(job, stage: .encoding,
                                       progress: 0.02 + encodeProgress * 0.97,
                                       message: "Title \(idx + 1)/\(titles.count) — \(Int(titleProgress * 100))% — \(eta)")
                    }
                }
                completedDuration += title.duration
                AppleDouble.strip(outURL)
                job.rippedOutputs.append(outURL)
                log("  Wrote: \(outName)")
            }

            let encodeSecs = Int(Date().timeIntervalSince(encodeStart))
            log("Encoded \(titles.count) title(s) in \(encodeSecs / 60)m \(encodeSecs % 60)s")

            // Post-rip cataloguing: contact sheets, chapter-fade scene splits,
            // menu stills/video, photo extraction. Best-effort — a catalogue
            // failure must never fail an otherwise-good rip. Runs catalog.sh on
            // the disc's source folder; the script reads the same catalogue
            // settings and skips anything already present.
            updateJob(job, stage: .complete, progress: 1.0, message: "Cataloguing…")
            await runCatalogue(discFolder: Self.projectRoot(forSource: job.sourceURL))

            updateJob(job, stage: .complete, progress: 1.0, message: "Complete!")
            job.status = .completed
            // Work changed the folder, so the page's file snapshot is a
            // description of the world before it. Cheap to retake, and a
            // stale one hides the file the job just produced.
            ProjectSnapshot.invalidateAll()
            log("Done → \(outputDir.path)")

            sendNotification(title: "Conversion Complete",
                             body: "\(job.displayName): \(titles.count) title(s) ripped with chapters.")

        } catch is CancellationError {
            job.status = .cancelled
            job.currentMessage = "Cancelled — partial MP4 kept"
            log("Cancelled: \(job.displayName) — partially encoded MP4 finalized and kept in Scenes/", level: .warning)
        } catch HandBrakeError.cancelled {
            job.status = .cancelled
            job.currentMessage = "Cancelled — partial MP4 kept"
            log("Cancelled: \(job.displayName) — partially encoded MP4 finalized and kept in Scenes/", level: .warning)
        } catch {
            job.status = .failed
            job.errorMessage = error.localizedDescription
            log("Error: \(error.localizedDescription)", level: .error)
        }

        stopStallTimer()
        closeLogFile()
    }

    /// Read a disc once, into a Master per non-Junk Title.
    ///
    /// One job, one visit to the disc. Titles are ripped in order and each one
    /// is kept the moment it lands, so an interrupted run keeps everything it
    /// already got — and re-running skips those and picks up where it stopped.
    @MainActor
    private func runMasterRip(job: ConversionJob) async {
        guard let spec = job.masterSpec else { return }
        job.status = .running
        job.rippedOutputs.removeAll()
        startStallTimer()
        startLogFile(for: job.displayName)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("masters-\(job.id.uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            let makeMKV = try MakeMKVService()
            updateJob(job, stage: .extracting, progress: 0.01, message: "Scanning disc with MakeMKV…")
            let mkvTitles = try await makeMKV.info(input: job.sourceURL)
            touchActivity()

            var kept = 0, skipped = 0
            for (idx, title) in spec.titles.enumerated() {
                try Task.checkCancellation()
                let base = Double(idx) / Double(spec.titles.count)
                let share = 1.0 / Double(spec.titles.count)

                if MasterStore.existing(titleIndex: title.index, duration: title.duration,
                                        sourceURL: job.sourceURL, project: spec.projectFolder) != nil {
                    log("Title \(title.index): master already here — skipped")
                    skipped += 1
                    continue
                }
                guard let target = MakeMKVService.matchTitle(
                    mkvTitles, duration: title.duration, chapterCount: title.chapterCount
                ) else {
                    // Not fatal: one title MakeMKV won't own shouldn't cost the
                    // rest of the disc, which is the expensive part.
                    log("Title \(title.index): no MakeMKV title matches "
                        + "\(Int(title.duration))s / \(title.chapterCount) chapters — skipped",
                        level: .warning)
                    skipped += 1
                    continue
                }

                let start = Date()
                let file = try await makeMKV.rip(input: job.sourceURL, titleID: target.id, to: tempDir) {
                    [weak self] progress in
                    Task { @MainActor in
                        guard let self else { return }
                        self.touchActivity()
                        self.updateJob(job, stage: .extracting,
                                       progress: 0.02 + (base + progress * share) * 0.97,
                                       message: "Title \(title.index) of \(spec.titles.count) — "
                                                + "\(Int(progress * 100))%")
                    }
                }
                let secs = Int(Date().timeIntervalSince(start))
                guard let master = MasterStore.keep(file, titleIndex: title.index,
                                                    duration: title.duration,
                                                    sourceURL: job.sourceURL,
                                                    project: spec.projectFolder) else {
                    throw MakeMKVError.ripFailed("could not write the master for title \(title.index)")
                }
                job.rippedOutputs.append(master)
                kept += 1
                log("  Master: \(master.lastPathComponent) (\(secs / 60)m \(secs % 60)s)")
            }

            updateJob(job, stage: .complete, progress: 1.0, message: "Complete!")
            job.status = .completed
            // Work changed the folder, so the page's file snapshot is a
            // description of the world before it. Cheap to retake, and a
            // stale one hides the file the job just produced.
            ProjectSnapshot.invalidateAll()
            log("Masters: \(kept) ripped, \(skipped) skipped — the disc is done being read")
            logProjectEvent(spec.projectFolder,
                            "Ripped \(kept) master(s) from \(job.sourceURL.lastPathComponent)")
            sendNotification(title: "Masters Ready",
                             body: "\(job.displayName): \(kept) lossless title(s).")
            if let project = projects.first(where: { $0.folderURL == spec.projectFolder }) {
                refreshProject(project)
            }
        } catch is CancellationError {
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            log("Cancelled: \(job.displayName) — \(job.rippedOutputs.count) master(s) kept", level: .warning)
        } catch MakeMKVError.cancelled {
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            log("Cancelled: \(job.displayName) — \(job.rippedOutputs.count) master(s) kept", level: .warning)
        } catch {
            job.status = .failed
            job.errorMessage = error.localizedDescription
            log("Error: \(error.localizedDescription)", level: .error)
            if !job.rippedOutputs.isEmpty {
                log("Partial: \(job.rippedOutputs.count) master(s) kept — re-running picks up from there",
                    level: .warning)
            }
        }
        stopStallTimer()
        closeLogFile()
        processQueue()
    }

    /// Queue the one-visit master rip for a disc.
    @MainActor
    func ripMasters(of project: DVDProject, source: DVDSource? = nil) {
        let disc = source ?? project.source
        guard let disc else { return }
        guard let scan = project.knownScans[disc.url] else {
            log("Rip Masters: \(disc.url.lastPathComponent) hasn't been scanned yet", level: .warning)
            return
        }
        let titles = scan.ripworthyTitles.map {
            ConversionJob.MasterRipSpec.Title(index: $0.index, duration: $0.duration,
                                              chapterCount: $0.chapters.count)
        }
        guard !titles.isEmpty else {
            log("Rip Masters: every title on \(disc.url.lastPathComponent) is marked Junk", level: .warning)
            return
        }
        let job = ConversionJob(sourceURL: disc.url)
        job.masterSpec = .init(titles: titles, projectFolder: project.folderURL,
                               label: "\(project.title) — \(titles.count) master(s)")
        jobs.append(job)
        let junk = scan.titles.count - titles.count
        log("Queued \(titles.count) master(s) from \(disc.url.lastPathComponent)"
            + (junk > 0 ? " (\(junk) title(s) skipped as junk)" : ""))
        processQueue()
    }

    /// Chapter-group rip, MakeMKV-style: ONE lossless makemkvcon pass over the
    /// title into a local temp MKV (disc-read bound, no transcode), then each
    /// scene group is cut out with ffmpeg -c copy — instant and lossless — into
    /// Scenes/ as "{base}, {fps}fps, {res}p.mkv". The disc is read exactly once
    /// no matter how many groups the user made — and the whole title is kept
    /// as a Master afterwards, so re-cutting never reads it again.
    @MainActor
    private func runChapterRip(job: ConversionJob) async {
        guard let spec = job.chapterSpec else { return }
        job.status = .running
        job.rippedOutputs.removeAll()
        startStallTimer()
        startLogFile(for: job.displayName)

        // Rip locally, split to the (possibly SMB) library: one write + one
        // read of the big file stay on local disk instead of the NAS.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("makemkv-\(job.id.uuidString)")
        var keepTempForInspection = false
        defer {
            if !keepTempForInspection {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        do {
            let makeMKV = try MakeMKVService()
            let ffmpeg = try FFmpegService()

            #if DEBUG
            _ = MasterStore.selfTest
            _ = MakeMKVService.selfTest
            ChapterGroup.namingSelfTest()
            #endif
            // The Master, if this title has already been read off the disc.
            // Marking a film and rendering it are separate (ADR 0002): once a
            // title is local and lossless, moving a scene boundary is an
            // ffmpeg copy, not another disc pass.
            let projectFolder = Self.projectRoot(forSource: job.sourceURL)
            var intermediateURL: URL
            var ripped = false

            // One row for the disc pass, one per scene it will cut out. The
            // disc pass is the slow one and always will be; naming the cuts
            // separately is what makes that obvious instead of looking like a
            // stalled bar.
            job.steps = [ConversionJob.JobStep(label: "Rip title \(spec.titleIndex) to MKV")]
                + spec.groups.map { ConversionJob.JobStep(label: "Cut \($0.baseName)") }

            if let existing = MasterStore.existing(titleIndex: spec.titleIndex,
                                                   duration: spec.titleDuration,
                                                   sourceURL: job.sourceURL, project: projectFolder) {
                intermediateURL = existing
                log("Master already ripped — cutting from \(existing.lastPathComponent), disc not touched")
                job.finish(step: 0, detail: "already ripped — disc not touched")
                updateJob(job, stage: .extracting, progress: 0.80, message: "Using the local master…")
            } else {
                // STAGE 1: find the makemkvcon title matching the HandBrake scan
                // (their title ids differ; duration + chapter count agree).
                updateJob(job, stage: .extracting, progress: 0.01, message: "Scanning disc with MakeMKV...")
                let mkvTitles = try await makeMKV.info(input: job.sourceURL)
                touchActivity()
                guard let target = MakeMKVService.matchTitle(
                    mkvTitles, duration: spec.titleDuration, chapterCount: spec.titleChapterCount
                ) else {
                    throw MakeMKVError.infoFailed("no title matches \(Int(spec.titleDuration))s / \(spec.titleChapterCount) chapters")
                }
                log("MakeMKV title \(target.id) matches HandBrake title \(spec.titleIndex) (\(Int(target.duration))s, \(target.chapterCount) chapters)")
                if let why = MakeMKVService.matchWarning(target, duration: spec.titleDuration,
                                                         chapterCount: spec.titleChapterCount) {
                    log("Title match is uncertain — \(why). Check the result.", level: .warning)
                }

                // STAGE 2: one lossless pass over the whole title.
                let ripStart = Date()
                intermediateURL = try await makeMKV.rip(
                    input: job.sourceURL, titleID: target.id, to: tempDir
                ) { [weak self] progress in
                    Task { @MainActor in
                        guard let self else { return }
                        self.touchActivity()
                        let elapsed = Date().timeIntervalSince(ripStart)
                        let eta: String
                        if progress > 0.01 {
                            let remaining = elapsed / progress - elapsed
                            eta = remaining > 60 ? "\(Int(remaining / 60))m left" : "\(Int(remaining))s left"
                        } else {
                            eta = "calculating..."
                        }
                        job.advance(step: 0, progress: progress, detail: eta)
                        self.updateJob(job, stage: .extracting,
                                       progress: 0.02 + progress * 0.78,
                                       message: "Lossless MKV rip — \(Int(progress * 100))% — \(eta)")
                    }
                }
                ripped = true
                let ripSecs = Int(Date().timeIntervalSince(ripStart))
                log("Ripped lossless MKV in \(ripSecs / 60)m \(ripSecs % 60)s")
                job.finish(step: 0, detail: "\(ripSecs / 60)m \(ripSecs % 60)s")
            }
            try Task.checkCancellation()

            // The MKV's own chapter marks are the authoritative cut points —
            // but they are NOT necessarily the picker's chapter numbers.
            let mkvChapters = try await ffmpeg.probeChapters(file: intermediateURL)
            #if DEBUG
            _ = Self.chapterShiftSelfTest
            #endif
            var chapterShift = 0
            if mkvChapters.count != spec.titleChapterCount {
                let mkvDurations = mkvChapters.map { $0.end - $0.start }
                chapterShift = Self.chapterShift(scan: spec.chapterDurations, mkv: mkvDurations)
                log("Chapter count differs: scan said \(spec.titleChapterCount), MKV has \(mkvChapters.count)"
                    + (chapterShift > 0
                       ? " — makemkvcon dropped the first \(chapterShift); chapter N maps to MKV chapter N−\(chapterShift)"
                       : " — cutting by position, ranges clamp to the MKV"),
                    level: .warning)
            }

            // ", {fps}fps, {res}p" suffix — probed once; -c copy outputs share
            // the intermediate's streams verbatim.
            var suffix = ""
            if let probe = try? await ffmpeg.probe(file: intermediateURL),
               let video = probe.streams?.first(where: { $0.codecType == "video" }),
               let height = video.height {
                suffix = " - \(height)p"
            }

            try FileManager.default.createDirectory(at: spec.outputDirectory, withIntermediateDirectories: true)
            let totalDuration = mkvChapters.last?.end

            // STAGE 3: cut each group out of the intermediate.
            for (idx, group) in spec.groups.enumerated() {
                try Task.checkCancellation()
                touchActivity()
                job.advance(step: idx + 1, progress: 0.1)
                updateJob(job, stage: .organizing,
                          progress: 0.80 + (Double(idx) / Double(spec.groups.count)) * 0.19,
                          message: "Scene \(idx + 1)/\(spec.groups.count): \(group.baseName)")

                let finalURL = spec.outputDirectory.appendingPathComponent("\(group.baseName)\(suffix).mkv")
                // Hidden temp name: a killed app never leaves a file that looks
                // like a finished scene.
                let partURL = spec.outputDirectory.appendingPathComponent(".part.\(group.baseName).mkv")

                let wholeTitle = group.chapters.lowerBound <= 1
                    && group.chapters.upperBound >= max(mkvChapters.count, spec.titleChapterCount)
                if wholeTitle {
                    // Single group covering everything — the whole title IS the
                    // output (chapters + names intact). Copied, not moved: the
                    // Master has to outlive this, or re-cutting later would
                    // mean reading the disc again.
                    try? FileManager.default.removeItem(at: finalURL)
                    try FileManager.default.copyItem(at: intermediateURL, to: finalURL)
                } else if mkvChapters.isEmpty {
                    throw MakeMKVError.ripFailed("ripped MKV has no chapter marks to cut at")
                } else {
                    // Picker chapter numbers → MKV chapter numbers, then clamp
                    // to what the MKV really has.
                    let wanted = (group.chapters.lowerBound - chapterShift)...(group.chapters.upperBound - chapterShift)
                    let startIdx = min(max(wanted.lowerBound, 1), mkvChapters.count) - 1
                    let endIdx = min(max(wanted.upperBound, 1), mkvChapters.count) - 1
                    let segStart = mkvChapters[startIdx].start
                    let segEnd = mkvChapters[endIdx].end

                    // Chapters re-based to the clip's own timeline (same
                    // FFMETADATA path splitWithMarkers uses).
                    let contained = mkvChapters.filter { $0.end > segStart && $0.start < segEnd - 0.001 }
                    var metadataURL: URL?
                    defer { if let m = metadataURL { try? FileManager.default.removeItem(at: m) } }
                    if !contained.isEmpty {
                        let url = FileManager.default.temporaryDirectory
                            .appendingPathComponent("chapters_\(UUID().uuidString).txt")
                        try Self.writeChapterMetadata(contained, segmentStart: segStart, segmentEnd: segEnd, to: url)
                        metadataURL = url
                    }

                    // -ss BEFORE -i: input-side seek. Output-side -ss keeps the
                    // source timestamps (packets at ~5000s), so the matroska
                    // muxer drops the rebased 0-based chapter track entirely —
                    // deep cuts came out chapterless. Input-seek starts the
                    // output timeline at 0, matching the rebased chapters, and
                    // skips demuxing everything before the cut.
                    var args: [String] = []
                    if segStart > 0 { args += ["-ss", String(format: "%.3f", segStart)] }
                    args += ["-i", intermediateURL.path]
                    if let m = metadataURL { args += ["-i", m.path] }
                    if let total = totalDuration, segEnd < total - 0.001 {
                        args += ["-t", String(format: "%.3f", segEnd - segStart)]
                    }
                    if metadataURL != nil { args += ["-map_metadata", "1", "-map_chapters", "1"] }
                    args += ["-c", "copy", "-y", partURL.path]

                    try await ffmpeg.runFFmpegWithProgress(arguments: args) { _ in }
                    // Never trust the exit code (repo convention): ffmpeg can
                    // report success and leave nothing useful behind — a full
                    // disk mid-mux, or a cut that resolved to no packets. A 0
                    // byte scene passed straight into rippedOutputs otherwise.
                    let cutSize = (try? FileManager.default.attributesOfItem(
                        atPath: partURL.path)[.size] as? Int) ?? 0
                    guard cutSize > 100_000 else {
                        throw MakeMKVError.ripFailed(
                            "\(finalURL.lastPathComponent): cut produced \(cutSize) bytes")
                    }
                    clearForReplacement(finalURL)
                    try FileManager.default.moveItem(at: partURL, to: finalURL)
                }

                // No "._" twin on the share: macOS stamps its own xattrs on
                // anything the app writes, SMB can't hold them, and the folder
                // ends up with a 4 KB sidecar beside every scene.
                AppleDouble.strip(finalURL)
                job.rippedOutputs.append(finalURL)
                let wrote = (try? FileManager.default.attributesOfItem(
                    atPath: finalURL.path)[.size] as? Int) ?? nil
                job.finish(step: idx + 1, detail: wrote.map {
                    ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
                })
                log("  Wrote: \(finalURL.lastPathComponent)")
            }

            // Every scene is written — now keep the whole title as the Master,
            // so the next boundary change is an ffmpeg copy instead of another
            // pass over the disc. Only after the cuts succeeded: a Master kept
            // from a run that failed halfway would be trusted next time.
            if ripped {
                if let master = MasterStore.keep(intermediateURL, titleIndex: spec.titleIndex,
                                                 duration: spec.titleDuration,
                                                 sourceURL: job.sourceURL, project: projectFolder) {
                    log("Master kept: \(master.path.replacingOccurrences(of: projectFolder.path + "/", with: ""))"
                        + " — re-cutting this title will not touch the disc")
                } else {
                    log("Master could not be kept — the next re-cut will read the disc again",
                        level: .warning)
                }
            }

            updateJob(job, stage: .complete, progress: 1.0, message: "Complete!")
            job.status = .completed
            // Work changed the folder, so the page's file snapshot is a
            // description of the world before it. Cheap to retake, and a
            // stale one hides the file the job just produced.
            ProjectSnapshot.invalidateAll()
            log("Done → \(spec.outputDirectory.path)")
            // The project that OWNS this output, found by containment.
            //
            // Not `outputDirectory.deletingLastPathComponent()`: masters land
            // in `<project>/Source/MKV`, so stepping up one lands on
            // `Source/` — which matches no project. The refresh below silently
            // never ran (a rip finished and the app still said "0 masters"
            // until something else rescanned) and the project event went into
            // a stray `Source/eventlog.txt` instead of the project's own.
            let owner = projects.first { spec.outputDirectory.path.hasPrefix($0.folderURL.path) }
            if settings.autoEncodeMP4, let owner {
                encodeToMP4(owner)
            }
            logProjectEvent(owner?.folderURL ?? spec.outputDirectory.deletingLastPathComponent(),
                            "Ripped \(job.rippedOutputs.count) MKV(s) from title \(spec.titleIndex): "
                            + job.rippedOutputs.map(\.lastPathComponent).joined(separator: "; "))
            sendNotification(title: "MKV Rip Complete",
                             body: "\(job.displayName): \(spec.groups.count) lossless MKV scene(s).")
            if let owner { refreshProject(owner) }
            // Scrub flow: straight into the marker editor — chapters seed the
            // markers, the user reviews boundaries on real frames, then splits.
            if spec.openInEditor, let ripped = job.rippedOutputs.first {
                openSceneEditor(url: ripped)
            }
        } catch is CancellationError {
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            job.failRemainingSteps()
            log("Cancelled: \(job.displayName)", level: .warning)
        } catch MakeMKVError.cancelled {
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            job.failRemainingSteps()
            log("Cancelled: \(job.displayName)", level: .warning)
        } catch {
            job.status = .failed
            job.errorMessage = error.localizedDescription
            job.failRemainingSteps()
            keepTempForInspection = FileManager.default.fileExists(atPath: tempDir.path)
            if keepTempForInspection {
                log("Intermediate MKV kept for inspection: \(tempDir.path)", level: .warning)
            }
            log("Error: \(error.localizedDescription)", level: .error)
            // Partial credit. Groups are written one at a time, so a failure on
            // group 3 still leaves 1 and 2 finished on the NAS. Without this the
            // job just says "failed" and the project never refreshes, so those
            // real scene files stay invisible in the UI and look like they need
            // re-ripping — an hour of disc reads thrown away for nothing.
            if !job.rippedOutputs.isEmpty {
                log("Partial: \(job.rippedOutputs.count) of \(spec.groups.count) scene(s) "
                    + "completed and were kept", level: .warning)
                logProjectEvent(spec.outputDirectory.deletingLastPathComponent(),
                                "Partial rip: kept \(job.rippedOutputs.count) scene(s) — "
                                + job.rippedOutputs.map(\.lastPathComponent).joined(separator: "; "))
                if let project = projects.first(where: {
                    $0.folderURL == spec.outputDirectory.deletingLastPathComponent()
                }) {
                    refreshProject(project)
                }
            }
        }

        stopStallTimer()
        closeLogFile()
    }


    /// Project root for a rip source: the folder containing the .iso, the DVD
    /// folder containing VIDEO_TS, or the folder itself for loose VTS files —
    /// hopping out of a Source/ subfolder (organize-dvd-collection layout).
    static func projectRoot(forSource url: URL) -> URL {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        var root = (isDir.boolValue && url.lastPathComponent.uppercased() != "VIDEO_TS")
            ? url
            : url.deletingLastPathComponent()
        // Climb out of `Source/` — and out of `Source/<disc name>/`, which is
        // where a disc sits once it has its own folder. Bounded, so a library
        // root that happens to be called "Source" can't spin this.
        let sourceNames: Set<String> = ["source", "sources"]
        for _ in 0..<2 {
            if sourceNames.contains(root.lastPathComponent.lowercased())
                || sourceNames.contains(root.deletingLastPathComponent().lastPathComponent.lowercased()) {
                root = root.deletingLastPathComponent()
            }
        }
        return root
    }

    // MARK: - Metadata browser import

    /// Grab the browser's current page and run the vendored metadata-scraper.py
    /// on it: writes metadata.md (never overwrites) and downloads front/back
    /// cover art into the project folder, then refreshes the library entry.
    @MainActor
    func importMetadata(from controller: MetadataBrowserController, into project: DVDProject) async {
        guard let site = controller.currentSite else {
            log("Metadata import: \(MetadataBrowserError.unsupportedPage.localizedDescription)", level: .warning)
            return
        }
        do {
            let html = try await controller.pageHTML()
            let pageURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("metadata-page-\(UUID().uuidString).html")
            defer { try? FileManager.default.removeItem(at: pageURL) }
            try html.write(to: pageURL, atomically: true, encoding: .utf8)
            await importMetadataFile(pageURL, site: site, project: project,
                                     sourceURL: controller.currentURL?.absoluteString)
        } catch {
            log("Metadata import failed: \(error.localizedDescription)", level: .error)
        }
    }

    /// Scraper leg, shared by the browser button and the automation endpoint:
    /// hand a saved HTML page to metadata-scraper.py for one project.
    @MainActor
    func importMetadataFile(_ htmlURL: URL, site: MetadataSite, project: DVDProject,
                            sourceURL: String? = nil) async {
        // Native import first: the engine parses with the page's definition
        // and MetadataImport writes. A saved file names no host, so the
        // definition is sniffed from the markup and the URL recovered from
        // the page's own canonical link. The vendored python stays as the
        // fallback until the strip removes it.
        if let html = try? String(contentsOf: htmlURL, encoding: .utf8),
           let (pageURL, definition) = MetadataImport.resolve(html: html, declaredURL: sourceURL) {
            do {
                var options = MetadataImport.Options()
                options.replaceArtwork = metadataBrowserReplacesArtwork
                options.stageArtwork = !metadataBrowserReplacesArtwork
                options.sourceURL = sourceURL
                let messages = try await MetadataImport.run(html: html, url: pageURL,
                                                            projectFolder: project.folderURL,
                                                            options: options)
                let summary = messages.joined(separator: "; ")
                log("Metadata import: \(summary)")
                logProjectEvent(project.folderURL, "Metadata import (\(definition.name)): \(summary)")
                // A facts site done → chase the credits site automatically,
                // exactly as the python path did for the Marketplace.
                await finishMetadataImport(project: project, sourceLabel: definition.name,
                                           chaseCredits: definition.movie?.scenes == nil)
                return
            } catch {
                log("Native metadata import failed (\(error.localizedDescription)) — falling back to the python writer",
                    level: .warning)
            }
        }
        guard let scraper = settings.vendoredScript("metadata-scraper.py") else {
            log("Metadata import: \(MetadataBrowserError.scraperMissing.localizedDescription)", level: .error)
            return
        }

        // Mistake insurance: the previous metadata.md is snapshotted into
        // local Application Support history before the scraper touches it.
        ProjectMetadataService.snapshotHistory(projectFolder: project.folderURL)

        do {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            // Point the writer at the same list this app maintains. Without it
            // the script falls back to a copy in the checkout, so the two
            // writers order cast lists differently the moment the list moves
            // out of the repo — which is exactly what just happened.
            var env = ProcessInfo.processInfo.environment
            env["PREFERRED_PERFORMERS_FILE"] =
                ProjectMetadataService.preferredPerformersFileURL.path
            process.environment = env
            // --replace-artwork: this ran because someone picked a page, so
            // take THIS source's covers even if decent ones already exist.
            // The zsh organize pass omits it and leaves good art alone.
            process.arguments = [scraper.path, project.folderURL.path,
                                 site.scraperFlag, htmlURL.path,
                                 "--download-artwork", "--replace-artwork"]
            // Don't overwrite a cover the user liked — the new one lands beside
            // it and they say yes or no with both on screen. UNLESS this run is
            // Update Artwork, where picking the page IS saying yes: staging
            // there means the button does nothing visible and the covers you
            // asked for sit in a file you have to go find.
            if !metadataBrowserReplacesArtwork {
                process.arguments? += ["--stage-artwork"]
            }
            // The page it came from, recorded in metadata.md so the DVD page
            // can link straight back to it.
            if let sourceURL, !sourceURL.isEmpty {
                process.arguments? += ["--source-url", sourceURL]
            }
            // Finder-launched apps have no locale env; python3 fatally errors
            // without one (nl_langinfo(CODESET) failed).
            // MERGED into the env built above, not assigned over it — that
            // second assignment threw away PREFERRED_PERFORMERS_FILE and left
            // the writer falling back to its own copy of the list, which is
            // precisely the drift the comment up there warns about.
            process.environment = env
                .merging(["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]) { current, _ in current }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let handle = pipe.fileHandleForReading
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                process.terminationHandler = { _ in cont.resume() }
            }
            let output = String(data: handle.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if process.terminationStatus == 0 {
                log("Metadata import: \(output.isEmpty ? "done" : output)")
                logProjectEvent(project.folderURL, "Metadata import (\(site.label)): \(output.isEmpty ? "done" : output)")
                await finishMetadataImport(project: project, sourceLabel: site.label,
                                           chaseCredits: site == .marketplace)
            } else {
                log("Metadata import failed: \(output)", level: .error)
            }
        } catch {
            log("Metadata import failed: \(error.localizedDescription)", level: .error)
        }
    }

    /// Saved source pages ("Metadata Sources/*.html") imported natively, as
    /// one batch so a fresh metadata.md merges every page rather than the
    /// first one processed. Organize's hands-free pass: covers land directly
    /// when absent and existing art is left alone.
    @MainActor
    private func importSavedMetadataPages(of project: DVDProject) async {
        let folder = project.folderURL
        guard !FileManager.default.fileExists(
            atPath: ProjectLayout.metadataMarkdown(of: folder).path) else { return }
        let dir = folder.appendingPathComponent("Metadata Sources", isDirectory: true)
        let pages = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["html", "htm"].contains($0.pathExtension.lowercased()) }
        var batch: [(html: String, url: URL)] = []
        for page in pages {
            guard let html = try? String(contentsOf: page, encoding: .utf8),
                  let (url, _) = MetadataImport.resolve(html: html, declaredURL: nil)
            else { continue }
            batch.append((html, url))
        }
        guard !batch.isEmpty else { return }
        do {
            let messages = try await MetadataImport.runBatch(pages: batch, projectFolder: folder,
                                                             options: MetadataImport.Options())
            log("Saved pages: \(messages.joined(separator: "; "))")
            logProjectEvent(folder, "Saved pages import: \(messages.joined(separator: "; "))")
            ProjectMetadataService.invalidate(folder)
        } catch {
            log("Saved pages import failed: \(error.localizedDescription)", level: .warning)
        }
    }

    /// Everything both import paths do after the writer has run: cache
    /// invalidation, cover cleanup, artwork confirmation, and the automatic
    /// credits chase for a facts-only source.
    @MainActor
    private func finishMetadataImport(project: DVDProject, sourceLabel: String,
                                      chaseCredits: Bool) async {
        ProjectMetadataService.invalidate(project.folderURL)
        noteDiscFeatures(of: project)
        // Scans arrive with a slab of scanner-bed white down one edge
        // often enough to be worth checking every download.
        for cover in CoverChange.coverFiles(in: project.folderURL) {
            if let trim = CoverArt.trimWhiteBorder(at: cover) {
                log("Cover: trimmed white border on \(cover.lastPathComponent) — \(trim)")
                CoverThumbs.invalidate([cover])
            }
            // Freshly downloaded poster art arrives at whatever the
            // source chose to serve — 1.3 MB on average across this
            // library and up to 30 MB. Nothing ever draws it wider
            // than a few hundred points, and every one of those bytes
            // crosses SMB each time a page needs the cover.
            //
            // Only `cover-*` files, which are the ones this import
            // just wrote. Loose artwork a person put in the folder is
            // theirs and is not touched.
            if let saving = ImageOptimizer.optimize(at: cover) {
                log("Cover: optimized \(cover.lastPathComponent) — \(saving.text)")
                CoverThumbs.invalidate([cover])
            }
        }
        refreshProject(project)
        if metadataBrowserReplacesArtwork {
            // Already replaced, so there is nothing to confirm. Drop
            // the cached thumbnails or the page keeps drawing the old
            // cover from a decode that is no longer on disk.
            CoverThumbs.invalidate(CoverChange.coverFiles(in: project.folderURL))
            log("Artwork updated from \(sourceLabel)")
            logProjectEvent(project.folderURL, "Artwork updated from \(sourceLabel)")
        } else {
            pendingCoverChange = CoverChange(project: project)
        }
        // A facts source done → try the credits site automatically (scene
        // data + performers). No exact match / DNS-blocked → logged, the
        // user finishes by hand.
        if chaseCredits {
            await autoFetchIAFD(for: project)
        }
    }

    /// Try IAFD hands-free: exact-match the title in IAFD search, fetch the
    /// movie page, and append the IAFD section (performers + scenes) to
    /// metadata.md. Quietly steps aside when there's no clean match, when the
    /// section already exists, or when iafd.com is unreachable (Tailscale DNS).
    /// Series-aware exact match: an unnumbered first release equals its "1"
    /// ("Title" ≡ "Title 1"), but explicit numbers must match exactly
    /// ("Title 4" only matches "Title 4"). Case/punctuation-insensitive.
    static func titlesMatch(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let na = norm(a), nb = norm(b)
        return na == nb || na == nb + "1" || na + "1" == nb
    }

    @MainActor
    @discardableResult
    func autoFetchIAFD(for project: DVDProject) async -> String? {
        do {
            let service = MetadataFetcher()
            let results = try await service.search(title: project.title)
            guard let hit = results.first(where: { Self.titlesMatch($0.title, project.title) })
                    ?? (results.count == 1 ? results.first : nil) else {
                // We got a real results page and read it; nothing on it is
                // this title. That is a genuine answer, and the fix is a human
                // looking at the same page — so say exactly that rather than
                // blaming the folder name.
                log("IAFD: \(results.count) result(s) for \(project.title), none an exact match — open Find Metadata to pick",
                    level: .warning)
                return results.isEmpty
                    ? "The search page listed no titles at all — open Find Metadata and try a shorter title"
                    : "\(results.count) result(s), none matching \"\(project.title)\" exactly — open Find Metadata to pick the right one"
            }
            try await importIAFD(fromMovieURL: hit.url, for: project)
            return nil
        } catch ProjectMetadataService.MetadataError.alreadyHasIAFD {
            log("IAFD: metadata.md already has an IAFD section")
            return nil
        } catch {
            log("IAFD auto-lookup failed: \(error.localizedDescription)", level: .warning)
            return "IAFD lookup failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Metadata that needs a person

    /// Why a project's metadata is still incomplete after an automatic pass,
    /// keyed by folder. Metadata IS the point of this app, so a failed lookup
    /// can't just scroll past in the log — it has to stay visible on the
    /// project until somebody deals with it.
    ///
    /// Deliberately NOT a modal: organize runs as a queue, and popping a
    /// browser mid-batch would hijack the machine. It surfaces and waits.
    var metadataIssues: [URL: String] = [:]

    /// Record what's still missing after an automatic pass, in the words of
    /// whichever lookup came up short. Nothing missing clears the flag.
    private func noteMetadataGaps(for folder: URL, marketplace: String?, iafd: String?) {
        ProjectMetadataService.invalidate(folder)
        let project = projects.first { $0.folderURL == folder }
        let hasScenes = ProjectMetadataService.read(projectFolder: folder)?.hasUsableBreakdown == true
        let hasCover = project?.coverFront != nil
        var gaps: [String] = []
        if !hasCover {
            gaps.append(marketplace ?? "No cover art — Marketplace has nothing for this title yet")
        }
        if !hasScenes {
            gaps.append(iafd ?? "No IAFD scene breakdown — rip names come from it, so this one matters")
        }
        guard !gaps.isEmpty else { clearMetadataIssue(folder); return }
        metadataIssues[folder] = gaps.joined(separator: " · ")
        logProjectEvent(folder, "Metadata needs a person: \(gaps.joined(separator: " · "))")
        offerScraper(for: folder, breakdownMissing: !hasScenes)
    }

    /// Bring the scraper up so a failed lookup can be fixed now, instead of
    /// leaving a banner to be found again later.
    ///
    /// Only when nothing else is queued. Organize runs as a batch, and a
    /// WKWebView sheet arriving in the middle of forty projects is the machine
    /// being taken away from you — which is exactly why this used to surface
    /// and wait. The narrow case is the one that was actually annoying: you
    /// organized ONE project, you are looking at it, and the fix is one page
    /// away. A batch still leaves the banner and the bell.
    ///
    /// It also refuses to appear over anything else already open, because a
    /// sheet that replaces the Scene Ripper mid-markup costs more than it saves.
    private func offerScraper(for folder: URL, breakdownMissing: Bool) {
        guard organizeQueue.isEmpty,
              activeMetadataBrowser == nil,
              activeChapterSession == nil,
              activeSceneDetails == nil,
              activeBreakdownEditor == nil,
              let project = projects.first(where: { $0.folderURL == folder })
        else { return }
        // Aimed at the site that came up short. The breakdown is the half rip
        // naming depends on, so it wins when both are missing.
        let service = (breakdownMissing ? MetadataSite.iafd : .marketplace).displayName
        log("Metadata: opening \(service) for \(project.title) — "
            + "the automatic pass came up short")
        metadataBrowserService = service
        metadataBrowserURL = nil
        activeMetadataBrowser = project
    }

    func clearMetadataIssue(_ folder: URL) {
        metadataIssues[folder] = nil
    }

    /// True once the project has what an automatic pass was trying to get.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func metadataLooksComplete(_ folder: URL) -> Bool {
        guard let meta = ProjectMetadataService.read(projectFolder: folder) else { return false }
        return meta.hasUsableBreakdown
    }

    /// Fetch one IAFD movie page and save its metadata into the project —
    /// shared by the auto-lookup and the manual pick-the-right-movie sheet.
    @MainActor
    func importIAFD(fromMovieURL urlString: String, for project: DVDProject) async throws {
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        let meta = try await MetadataFetcher().fetchMetadata(from: url)
        log("Parsed \(meta.title) via " + (meta.scraperName.map { "the \($0) scraper definition" }
                                           ?? "the built-in parser")
            + " — \(meta.allPerformers.count) cast, \(meta.scenes.count) scene(s)")
        // Headshots land in the shared performer database before the save —
        // even an alreadyHasIAFD outcome keeps the pictures.
        let pics = await PerformerStore.shared.fetchHeadshots(for: meta.allPerformers)
        if pics > 0 {
            headshotsVersion += 1
            log("Performer pics: \(pics) downloaded")
        }
        try ProjectMetadataService.saveIAFD(meta, sourceURL: urlString, projectFolder: project.folderURL)
        log("IAFD: imported \(meta.title) — \(meta.scenes.count) scene(s)")
        logProjectEvent(project.folderURL, "IAFD import: \(meta.title) — \(meta.scenes.count) scene(s)")
        if let current = projects.first(where: { $0.folderURL == project.folderURL }) {
            refreshProject(current)
        }
    }

    // MARK: - Scene thumbnails

    /// Preview frames are decoded on demand into memory by VideoFrameView —
    /// 0.05 s warm, 0.7 s cold over the NAS. Nothing is generated ahead of
    /// time and nothing is stored, so the old sweep is gone.

    // MARK: - Organize (folder layout)

    /// Run the vendored organize-dvd.zsh on a title folder: DVD sources move to
    /// Source/, videos to Scenes/, images to Screens/, covers stay at the root,
    /// macOS sidecars are cleaned. Safe by design — never overwrites, unknown
    /// files stay put. Refreshes the library entry (or whole library) after.
    func organizeFolder(_ folder: URL) {
        Task { @MainActor in
            await organizeFolderAsync(folder)
        }
    }

    /// Awaitable organize (used directly by the one-button pipeline).
    @MainActor
    func organizeFolderAsync(_ folder: URL) async {
        guard let script = settings.vendoredScript("organize-dvd.zsh") else {
            log("Organize skipped — organize-dvd.zsh not found", level: .warning)
            return
        }

        log("Organizing \(folder.lastPathComponent)...")
        do {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [script.path, folder.path]
            process.qualityOfService = .utility
            // APP_MODE prints instead of osascript dialogs; live Marketplace
            // lookup (Safari automation) stays off inside the app. LANG keeps
            // the script's python3 leg alive under Finder-launched (no-locale)
            // environments.
            var environment = ProcessInfo.processInfo.environment.merging([
                "DVD_ORGANIZER_APP_MODE": "1",
                "DVD_ORGANIZER_SKIP_LIVE_LOOKUP": "1",
            ]) { _, new in new }
            if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            do {
                try process.run()
                let handle = pipe.fileHandleForReading
                // Read as it runs, not at the end: "@step …" lines drive the
                // Organize button's label so the user sees which phase is
                // happening instead of a spinner that says nothing.
                let collected = Collected()
                handle.readabilityHandler = { pipe in
                    let chunk = pipe.availableData
                    guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }
                    let lines = text.split(separator: "\n").map(String.init)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        for line in lines {
                            if let step = line.split(separator: " ", maxSplits: 1).first, step == "@step" {
                                let message = String(line.dropFirst("@step ".count))
                                self.setOrganizeStatus(message + "…", for: folder)
                                self.log("  organize: \(message)")
                            } else {
                                await collected.append(line)
                                self.log("  organize: \(line)")
                            }
                        }
                    }
                }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    process.terminationHandler = { _ in cont.resume() }
                }
                handle.readabilityHandler = nil
                // Whatever arrived between the last read and exit.
                if let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8), !tail.isEmpty {
                    for line in tail.split(separator: "\n") where !line.hasPrefix("@step ") {
                        await collected.append(String(line))
                        log("  organize: \(line)")
                    }
                }
                if let summary = await collected.last {
                    logProjectEvent(folder, "Organized: \(summary)")
                }
                // The script has just put every disc into Source/. Now give
                // each one its own folder, so its Masters have somewhere to
                // live that says which disc they came from. Organize is the
                // ONLY place this happens — see SourceMigration.
                if let project = projects.first(where: { $0.folderURL == folder }) {
                    migrateSourceLayout(of: project)
                }
                if let project = projects.first(where: { $0.folderURL == folder }) {
                    refreshProject(project)
                } else if settings.libraryRoots.contains(where: { folder.path.hasPrefix($0.path) }) {
                    loadLibrary(forceRescan: true)
                }
            } catch {
                log("Organize failed — \(error.localizedDescription)", level: .error)
            }
        }
    }

    /// Give each of a project's discs its own folder under `Source/`.
    ///
    /// The Scan survives the move because a Scan is keyed by the disc's
    /// IDENTITY, not its path — that ordering is the whole reason identity
    /// came first. The chapter thumbnails are the one thing that ISN'T:
    /// they're cached under the source path, so they are carried across
    /// explicitly or the next Scene Ripper open re-decodes every frame.
    @MainActor
    private func migrateSourceLayout(of project: DVDProject) {
        #if DEBUG
        SourceMigration.selfTest()
        #endif
        let titles = project.knownScans.values.flatMap { $0.titles.map(\.index) }
        let result = SourceMigration.run(project: project.folderURL, sources: project.allSources)
        guard result.didAnything else { return }
        for (from, to) in result.relocations {
            ChapterThumbnailService.relocate(from: from, to: to, titles: Set(titles))
        }
        for line in result.moved {
            log("  organize: disc folder — \(line)")
        }
        for problem in result.problems {
            log("  organize: could not move \(problem)", level: .warning)
        }
        if !result.moved.isEmpty {
            logProjectEvent(project.folderURL,
                            "Gave \(result.moved.count) disc(s) their own folder under Source/")
        }
    }

    /// Turn one folder of several films into a collection of projects.
    ///
    /// Like the disc migration above, this only ever runs from a button — and
    /// unlike it, from a button pressed on a PREVIEW of every move, because
    /// this one renames the folder the user was looking at.
    ///
    /// It does not go on to organize the new projects. Seven organizes is a
    /// batch, and the point of splitting is that each film is now its own
    /// thing to decide about.
    @MainActor
    func splitIntoCollection(_ plan: CollectionSplit.Plan) {
        #if DEBUG
        CollectionSplit.selfTest()
        #endif
        log("Splitting \(plan.parent.lastPathComponent) into \(plan.members.count) projects…")
        let titles = projects.first { $0.folderURL == plan.parent }
            .map { Set($0.knownScans.values.flatMap { $0.titles.map(\.index) }) } ?? []
        let result = CollectionSplit.apply(plan)
        for (from, to) in result.relocations {
            // Chapter thumbnails are cached under the source PATH — the one
            // thing a move doesn't carry, and re-decoding them is a disc pass.
            ChapterThumbnailService.relocate(from: from, to: to, titles: titles)
        }
        for line in result.created { log("  split: \(line)") }
        for problem in result.problems { log("  split: \(problem)", level: .warning) }
        guard let collection = result.collection else {
            log("Split failed — nothing was moved", level: .error)
            return
        }
        for member in plan.members {
            logProjectEvent(collection.appendingPathComponent(member.name, isDirectory: true),
                            "Split out of \(plan.parent.lastPathComponent)")
        }
        log("\(plan.collectionName): \(result.created.count) project(s) now in "
            + collection.lastPathComponent)
        // The folder the library was told about no longer exists under that
        // name, so nothing short of a full rescan is honest here.
        loadLibrary(forceRescan: true)
    }

    /// Result lines gathered off the streaming pipe (the reader runs on its
    /// own queue, so the buffer needs an actor rather than a plain array).
    private actor Collected {
        private var lines: [String] = []
        func append(_ line: String) { lines.append(line) }
        var last: String? { lines.last }
    }

    /// Run the catalogue orchestrator (catalog.sh) on a finished disc folder.
    /// Best-effort: any failure is logged, never thrown — the rip is already done.
    private func runCatalogue(discFolder: URL) async {
        // catalog.sh lives at the repo root, two levels above the .app bundle
        // (…/DVDtoMP4/build/DVDtoMP4.app), else the configured tools folder.
        let candidates = settings.toolRoots.map { $0.appendingPathComponent("catalog.sh") }
        guard let script = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            log("Catalogue skipped — catalog.sh not found", level: .warning)
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [script.path, discFolder.path]
        process.qualityOfService = .utility
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            let handle = pipe.fileHandleForReading
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                process.terminationHandler = { _ in cont.resume() }
            }
            if let out = String(data: handle.readDataToEndOfFile(), encoding: .utf8), !out.isEmpty {
                for line in out.split(separator: "\n") { log("  catalogue: \(line)") }
            }
            log("Catalogue complete → \(discFolder.lastPathComponent)")
        } catch {
            log("Catalogue skipped — \(error.localizedDescription)", level: .warning)
        }
    }

    // MARK: - Legacy FFmpeg Pipeline

    // ponytail: unused since the HandBrakeCLI pipeline replaced it for DVD sources —
    // kept as a fallback until the new flow is proven, then delete along with
    // DVDExtractor/Encoder/SceneDetector wiring.
    @MainActor
    private func runPipeline(job: ConversionJob) async {
        job.status = .running
        startStallTimer()
        startLogFile(for: job.displayName)

        // Create services
        let ffmpeg: FFmpegService
        do {
            ffmpeg = try FFmpegService()
        } catch {
            // Fallback to system FFmpeg for development
            ffmpeg = FFmpegService(ffmpegPath: "/opt/homebrew/bin/ffmpeg", ffprobePath: "/opt/homebrew/bin/ffprobe")
            log("Using system FFmpeg (bundled not found)", level: .warning)
        }

        let isoService = ISOService()
        let extractor = DVDExtractor(ffmpeg: ffmpeg)
        let sceneDetector = SceneDetector(ffmpeg: ffmpeg)
        let encoder = Encoder(ffmpeg: ffmpeg, settings: settings)
        let organizer = FileOrganizer(settings: settings)

        // Create temporary workspace
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("dvd2mp4_\(job.id.uuidString)")
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            job.status = .failed
            job.errorMessage = "Could not create work directory: \(error.localizedDescription)"
            log("Failed: \(error.localizedDescription)", level: .error)
            return
        }
        job.workDirectory = workDir

        // ETA tracking
        var encodeStartTime: Date?
        var totalDuration: Double = 0

        do {
            // STAGE 1: Mount
            var sourceDir: URL
            var mountPoint: URL?

            if job.isISO {
                updateJob(job, stage: .mounting, progress: 0, message: "Mounting...")
                let mp = try await isoService.mount(iso: job.sourceURL)
                mountPoint = mp
                job.mountPoint = mp
                sourceDir = mp
                touchActivity()
            } else {
                sourceDir = job.sourceURL
            }

            guard await isoService.findVideoTS(in: sourceDir) != nil else {
                throw ISOError.videoTSNotFound
            }

            // STAGE 2: Analyze DVD (uses lsdvd — same as Handbrake)
            updateJob(job, stage: .extracting, progress: 0.02, message: "Analyzing DVD...")

            let extraction = try await extractor.extract(
                discPath: sourceDir,
                minDuration: settings.minTitleDuration
            )
            touchActivity()

            let titleCount = extraction.titles.count
            totalDuration = extraction.titles.reduce(0) { $0 + $1.duration }
            let totalMins = Int(totalDuration / 60)
            log("Found \(titleCount) title(s), \(totalMins) min total")
            for title in extraction.titles {
                let mins = Int(title.duration / 60)
                let secs = Int(title.duration) % 60
                log("  Title \(title.titleNumber): \(mins)m\(secs)s, \(title.chapters) chapter(s)")
            }

            guard !extraction.titles.isEmpty else {
                throw ISOError.videoTSNotFound
            }

            // Create FFmpeg inputs (concat lists pointing to VOBs — no copying)
            var titleInputs: [Int: ConcatInput] = [:]
            for title in extraction.titles {
                titleInputs[title.titleNumber] = try await extractor.createTitleInput(title: title, in: workDir)
            }

            // STAGE 3: Scene detection
            var allScenes: [SceneMap] = []

            if settings.sceneDetectionEnabled {
                updateJob(job, stage: .detecting, progress: 0.05, message: "Detecting scenes...")

                for (idx, title) in extraction.titles.enumerated() {
                    try Task.checkCancellation()
                    touchActivity()
                    guard let titleInput = titleInputs[title.titleNumber] else { continue }

                    let scenes = try await sceneDetector.detectScenes(
                        input: titleInput,
                        titleNumber: title.titleNumber
                    ) { [weak self] scanProgress in
                        Task { @MainActor in
                            guard let self else { return }
                            self.touchActivity()
                            let overall = 0.05 + 0.05 * (Double(idx) + scanProgress) / Double(titleCount)
                            self.updateJob(job, stage: .detecting, progress: overall,
                                           message: "Scanning title \(idx + 1)/\(titleCount) — \(Int(scanProgress * 100))%")
                        }
                    }
                    allScenes.append(scenes)
                }

                let totalSceneCount = allScenes.reduce(0) { $0 + $1.scenes.count }
                log("Detected \(totalSceneCount) scene(s)")
            } else {
                for title in extraction.titles {
                    guard let _ = titleInputs[title.titleNumber] else { continue }
                    allScenes.append(SceneMap(
                        titleNumber: title.titleNumber,
                        scenes: [SceneInfo(sceneNumber: 1, startTime: 0, endTime: title.duration)]
                    ))
                }
            }

            // STAGE 4: ENCODE (this is where 95% of the time is spent)
            let vsAvailable = await ffmpeg.isVapourSynthAvailable
            let useQTGMC = settings.useQTGMC && settings.deinterlaceEnabled && vsAvailable
            log("Encoding: \(useQTGMC ? "QTGMC → 59.94fps" : "FFmpeg \(settings.deinterlaceFilter)"), CRF \(settings.crfQuality), preset: \(settings.encodingPreset)")

            var allEncodedFiles: [URL] = []
            var allSubtitleFiles: [URL] = []
            let encodingDir = workDir.appendingPathComponent("encoded")
            try FileManager.default.createDirectory(at: encodingDir, withIntermediateDirectories: true)

            let totalScenes = allScenes.reduce(0) { $0 + $1.scenes.count }
            var completedScenes = 0
            encodeStartTime = Date()

            for scenes in allScenes {
                try Task.checkCancellation()
                touchActivity()
                guard let titleInput = titleInputs[scenes.titleNumber] else { continue }

                let encoded = try await encoder.encodeTitle(
                    input: titleInput,
                    scenes: scenes,
                    outputDirectory: encodingDir,
                    baseName: job.displayName,
                    onStatus: { [weak self] _ in
                        Task { @MainActor in self?.touchActivity() }
                    }
                ) { sceneNum, totalInTitle, sceneProgress in
                    let overallSceneIndex = completedScenes + sceneNum - 1
                    let encodeProgress = (Double(overallSceneIndex) + sceneProgress) / Double(totalScenes)
                    let overallProgress = 0.10 + encodeProgress * 0.85  // encoding is 10%-95%

                    Task { @MainActor [weak self] in
                        guard let self, let startTime = encodeStartTime else { return }
                        self.touchActivity()

                        // Calculate ETA
                        let elapsed = Date().timeIntervalSince(startTime)
                        let eta: String
                        if encodeProgress > 0.01 {
                            let totalEstimated = elapsed / encodeProgress
                            let remaining = totalEstimated - elapsed
                            if remaining > 3600 {
                                eta = String(format: "%.1fh left", remaining / 3600)
                            } else if remaining > 60 {
                                eta = "\(Int(remaining / 60))m left"
                            } else {
                                eta = "\(Int(remaining))s left"
                            }
                        } else {
                            eta = "calculating..."
                        }

                        let pct = Int(sceneProgress * 100)
                        self.updateJob(job, stage: .encoding, progress: overallProgress,
                                       message: "Encoding \(sceneNum)/\(totalInTitle) — \(pct)% — \(eta)")
                    }
                }
                allEncodedFiles.append(contentsOf: encoded)
                completedScenes += scenes.scenes.count

                // Subtitles (silent — just touches activity)
                let subsDir = workDir.appendingPathComponent("subtitles_title_\(scenes.titleNumber)")
                let subs = try await encoder.extractSubtitles(
                    from: titleInput, to: subsDir,
                    onStatus: { [weak self] _ in Task { @MainActor in self?.touchActivity() } }
                )
                allSubtitleFiles.append(contentsOf: subs)
            }

            let encodeDuration = encodeStartTime.map { Int(Date().timeIntervalSince($0)) } ?? 0
            log("Encoded \(allEncodedFiles.count) file(s) in \(encodeDuration / 60)m \(encodeDuration % 60)s")

            // STAGE 5: Organize + cleanup
            updateJob(job, stage: .organizing, progress: 0.95, message: "Saving to output folder...")

            let outputDir = try await organizer.organize(
                encodedFiles: allEncodedFiles,
                extraction: extraction,
                baseName: job.displayName,
                subtitleFiles: allSubtitleFiles
            )
            touchActivity()

            if job.isISO, let mp = mountPoint {
                try? await isoService.unmount(mountPoint: mp)
            }
            if settings.cleanupTempFiles {
                await organizer.cleanup(workDirectory: workDir)
            }

            updateJob(job, stage: .complete, progress: 1.0, message: "Complete!")
            job.status = .completed
            // Work changed the folder, so the page's file snapshot is a
            // description of the world before it. Cheap to retake, and a
            // stale one hides the file the job just produced.
            ProjectSnapshot.invalidateAll()
            log("Done → \(outputDir.path)")
            stopStallTimer()

            // Send notification
            sendNotification(title: "Conversion Complete", body: "\(job.displayName) has been converted successfully.")

        } catch is CancellationError {
            job.status = .cancelled
            job.currentMessage = "Cancelled"
            log("Cancelled: \(job.displayName)", level: .warning)
        } catch {
            job.status = .failed
            job.errorMessage = error.localizedDescription
            log("Error: \(error.localizedDescription)", level: .error)

            // Cleanup on failure
            if job.isISO, let mp = job.mountPoint {
                try? await isoService.unmount(mountPoint: mp)
            }
        }

        stopStallTimer()
        closeLogFile()
    }

    // MARK: - Helpers

    /// Write an FFMETADATA1 chapter file for one exported segment, with each chapter's
    /// timestamps re-based to the clip timeline (shifted by -segmentStart, clamped to
    /// the segment) in milliseconds.
    private static func writeChapterMetadata(
        _ chapters: [ChapterInfo], segmentStart: Double, segmentEnd: Double, to url: URL
    ) throws {
        var lines = [";FFMETADATA1"]
        for ch in chapters {
            let start = max(0, ch.start - segmentStart)
            let end = min(ch.end, segmentEnd) - segmentStart
            let startMs = Int((start * 1000).rounded())
            let endMs = Int((max(start, end) * 1000).rounded())
            lines.append("[CHAPTER]")
            lines.append("TIMEBASE=1/1000")
            lines.append("START=\(startMs)")
            lines.append("END=\(endMs)")
            if let title = ch.title, !title.isEmpty {
                let safe = title
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "=", with: "\\=")
                    .replacingOccurrences(of: ";", with: "\\;")
                    .replacingOccurrences(of: "#", with: "\\#")
                    .replacingOccurrences(of: "\n", with: " ")
                lines.append("title=\(safe)")
            }
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor
    private func updateJob(_ job: ConversionJob, stage: ConversionStage, progress: Double, message: String?) {
        // Progress arrives once per pipe chunk, and HandBrake and makemkvcon
        // both emit many lines a second. Every write here is a write to an
        // @Observable job, which invalidates the queue panel, the status bar
        // and the bot — so the app was redrawing its whole right-hand side
        // dozens of times a second while the CPU was already saturated by the
        // encoder. Nothing on screen changes below a whole percent, so nothing
        // below a whole percent gets published.
        if job.currentStage == stage, job.currentMessage == message,
           Int(job.progress * 100) == Int(progress * 100) { return }
        job.currentStage = stage
        job.progress = progress
        job.currentMessage = message
    }

    func log(_ message: String, level: LogEntry.Level = .info) {
        let entry = LogEntry(message: message, level: level)
        logEntries.append(entry)
        activeJob?.logEntries.append(entry)

        // Write to log file
        writeToLogFile(entry)

        // Cap in-memory log size
        if logEntries.count > 1000 {
            logEntries.removeFirst(100)
        }
    }

    func clearLog() {
        logEntries.removeAll()
    }

    // MARK: - File Logging

    private static let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let logFileNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return f
    }()

    func startLogFile(for jobName: String? = nil) {
        // No vault, no log FILE. Every line still lands in the in-memory
        // Activity list, so the app is not silent — but a log names every
        // project it touches, and writing that in the clear is the one thing
        // the vault exists to prevent. Reached only from ContentView, which
        // does not exist until the vault is open, so in practice this guard
        // fires for the headless automation harness alone.
        guard let logDirectory else { return }
        let timestamp = Self.logFileNameFormatter.string(from: Date())
        let name = jobName.map { "\($0)_\(timestamp)" } ?? "session_\(timestamp)"
        let logFile = logDirectory.appendingPathComponent("\(name).log")

        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        logFileHandle = try? FileHandle(forWritingTo: logFile)
        logFileHandle?.seekToEndOfFile()
        liveLogFile = logFile

        // Write header
        let header = """
        ==========================================
        DVD to MP4 — Log started \(Self.logDateFormatter.string(from: Date()))
        Job: \(jobName ?? "session")
        Log file: \(logFile.path)
        ==========================================

        """
        logFileHandle?.write(header.data(using: .utf8) ?? Data())
        log("Log file: \(logFile.path)")
    }

    func closeLogFile() {
        logFileHandle?.closeFile()
        logFileHandle = nil
        liveLogFile = nil
        // Closed means finished: the next archive can MOVE it instead of
        // copying, so nothing is left behind on this Mac.
        scheduleLogArchive()
    }

    private func writeToLogFile(_ entry: LogEntry) {
        guard let handle = logFileHandle else { return }
        let timestamp = Self.logDateFormatter.string(from: entry.timestamp)
        let levelTag: String
        switch entry.level {
        case .info:    levelTag = "INFO"
        case .warning: levelTag = "WARN"
        case .error:   levelTag = "ERROR"
        }
        let line = "[\(timestamp)] [\(levelTag)] \(entry.message)\n"
        handle.write(line.data(using: .utf8) ?? Data())
        scheduleLogArchive()
    }

    // MARK: - Log archiving

    /// A minute of silence means the session is over for now.
    private static let logArchiveIdle: TimeInterval = 60

    private var logArchiveTimer: Timer?

    /// The file `logFileHandle` is open on — it must be copied, never moved.
    private var liveLogFile: URL?

    /// Push the archive out by another minute. Called on every line written,
    /// so it fires once things go quiet rather than in the middle of a rip.
    private func scheduleLogArchive() {
        logArchiveTimer?.invalidate()
        logArchiveTimer = Timer.scheduledTimer(withTimeInterval: Self.logArchiveIdle,
                                               repeats: false) { [weak self] _ in
            Task { @MainActor in self?.archiveLogs() }
        }
    }

    /// Move finished logs to the library and refresh the live one.
    ///
    /// Deliberately silent about routine work: logging its own success would
    /// write a line, which would reschedule the timer, which would archive
    /// again a minute later, forever. Only failures are worth a line, and a
    /// failure is rare enough not to spin.
    private func archiveLogs() {
        // Logs are written INSIDE the vault now, so the local copy and the
        // destination are the same directory and there is nothing to move.
        // Left as a guard rather than deleted: LogArchive still covers the
        // logs an older build left in Application Support, which migration
        // brings across.
        guard let destination = LibraryStore.logs, let local = logDirectory,
              local.standardizedFileURL != destination.standardizedFileURL else { return }
        let live = liveLogFile
        Task.detached(priority: .background) {
            let result = LogArchive.sync(localDir: local, live: live, to: destination)
            guard !result.failed.isEmpty else { return }
            await MainActor.run { [weak self] in
                self?.log("Could not archive \(result.failed.count) log file(s) to the library: "
                          + result.failed.joined(separator: ", "), level: .warning)
            }
        }
    }

    // MARK: - Stall Detection

    private func touchActivity() {
        lastActivityTime = Date()
    }

    private func startStallTimer() {
        stallTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = Date().timeIntervalSince(self.lastActivityTime)
            if elapsed > Self.stallTimeout {
                if let job = self.activeJob {
                    self.log("Job stalled after \(Int(elapsed))s of inactivity — cancelling", level: .warning)
                    self.cancelJob(job)
                }
            }
        }
    }

    private func stopStallTimer() {
        stallTimer?.invalidate()
        stallTimer = nil
    }

    // MARK: - Notifications

    private func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    #if DEBUG
    /// Activity list partitions each job into exactly one bucket (Queued, Running, Done)
    /// and loses none. Wired in checkForDuplicateSource self-tests.
    static let activityPartitionSelfTest: Void = {
        let url1 = URL(fileURLWithPath: "/test1", isDirectory: true)
        let url2 = URL(fileURLWithPath: "/test2", isDirectory: true)
        let url3 = URL(fileURLWithPath: "/test3", isDirectory: true)

        let j1 = ConversionJob(sourceURL: url1, jobType: .organize)
        j1.status = .queued
        let j2 = ConversionJob(sourceURL: url2, jobType: .organize)
        j2.status = .running
        let j3 = ConversionJob(sourceURL: url3, jobType: .organize)
        j3.status = .completed
        let j4 = ConversionJob(sourceURL: url1, jobType: .chapterRip)
        j4.status = .failed

        let jobs = [j1, j2, j3, j4]
        let queued = jobs.filter { $0.status == .queued }
        let running = jobs.filter { $0.status == .running }
        let done = jobs.filter { $0.status == .completed || $0.status == .failed }

        // ponytail: assert on structure, never on display strings. Each job ends
        // up in exactly one bucket.
        assert(queued.count == 1, "one queued job")
        assert(running.count == 1, "one running job")
        assert(done.count == 2, "two done jobs (completed + failed)")
        assert(queued.first?.id == j1.id)
        assert(running.first?.id == j2.id)
        assert(done.map(\.id).contains(j3.id) && done.map(\.id).contains(j4.id))
        assert(queued.count + running.count + done.count == jobs.count, "no jobs lost")
    }()
    #endif
}
