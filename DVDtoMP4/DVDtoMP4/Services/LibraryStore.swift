import Foundation

// Where the app's own data lives — on the library, not on this Mac.
//
// The rule: if losing it would cost real work, it belongs beside the library
// it describes. Application Support is for things this machine can rebuild by
// itself, and nothing else.
//
// It was not that. An audit found 97 MB local, including 85 MB of decoded
// chapter frames (154 discs), 341 downloaded headshots, and — worse than
// either — the ONLY copy of the metadata history and of the favourites list.
// A new Mac, a reinstall, or the Docker build meant re-reading every disc and
// re-downloading every face, and simply losing the other two.
//
// Split by what the data is ABOUT:
//
//   about one film   ->  <project>/Metadata/…      (ProjectLayout)
//   about the library ->  <root>/_DVD Stash/…      (here)
//   about this Mac    ->  Application Support      (window state, scan cache,
//                                                   logs, UserDefaults)
//
// The scan cache stays local on purpose — ADR 0001 calls it a disposable
// accelerator, and it is rebuilt by one listing. Settings, the PIN and the
// security-scoped bookmarks stay in UserDefaults because they are meaningless
// on another machine.
enum LibraryStore {

    /// Visible, not a dotfile. This holds a list of real people's names that
    /// somebody may want to edit in a text editor, and a hidden folder is a
    /// folder you cannot find when you need it.
    static let folderName = "_DVD Stash"

    /// The library this data belongs to.
    ///
    /// The FIRST configured root. Favourites and faces are not a fact about
    /// one root — somebody with two libraries wants one list, not two that
    /// drift — so they live with the first and every root reads them.
    static var root: URL? {
        AppSettings.shared.libraryRoots.first
    }

    /// Paths already created this launch.
    ///
    /// These getters are read from view bodies — `PerformerStore.directory` is
    /// consulted once per cast member per render — and since this data moved to
    /// the library, "make sure the folder exists" stopped being free and became
    /// an SMB round trip. Twenty faces re-rendering was forty blocking calls to
    /// a NAS on the main thread, which is a frozen app, not a slow one.
    ///
    /// So the answer is remembered. The first access per launch pays once; the
    /// rest are string arithmetic. Creating on READ at all is the belt-and-
    /// braces choice — every writer would otherwise need its own mkdir — and
    /// memoising keeps that convenience without the per-call cost.
    private static let ensured = NSMutableSet()
    private static let ensuredLock = NSLock()

    private static func ensure(_ url: URL) -> URL {
        ensuredLock.lock()
        let isNew = !ensured.contains(url.path)
        if isNew { ensured.add(url.path) }
        ensuredLock.unlock()
        if isNew {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    private static func folder(_ name: String) -> URL? {
        guard let root else { return nil }
        return ensure(root.appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true))
    }

    /// Downloaded performer headshots. Thousands of discs' worth of faces is
    /// not something to re-fetch because an app was reinstalled.
    ///
    /// LOCAL now, not on the library. Putting them on the NAS was right about
    /// durability and catastrophic for speed: a face is asked for once per cast
    /// member per render, and a stat over SMB is ~100x a local one. The vault
    /// answers both — local, and encrypted when the app is not running.
    static var performers: URL? { fast("Performers", legacy: "performers") }

    /// Scraped movie pages, 30-day expiry. A cache, but one that costs a
    /// Cloudflare round trip to refill — an SMB read beats that every time.
    static var scrapedPages: URL? { fast("Scraped Pages", legacy: "iafd-cache") }

    /// Stills lifted out of a scene, and the frames behind the scene cards.
    /// Pictures from the films themselves — the least deniable thing here.
    static var sceneStills: URL? { fast("Scene Stills", legacy: "scene-stills") }
    static var sceneFrames: URL? { fast("Scene Frames", legacy: "scene-frames") }

    /// Session logs, but only once they have gone quiet.
    ///
    /// Logs are the one thing that must NOT be written here directly: a log
    /// line is emitted from the middle of everything, including the main
    /// thread, and making one wait on a NAS is the same mistake as putting the
    /// library in a view body. They are written locally at full speed and
    /// archived after a minute of silence — see `LogArchive`.
    static var logs: URL? { fast("Logs", legacy: "logs") }

    /// The favourites list, as Markdown, because it is a list of names a
    /// person may well want to open and edit.
    static var favouritesFile: URL? {
        guard let root else { return nil }
        return ensure(root.appendingPathComponent(folderName, isDirectory: true))
            .appendingPathComponent("favorite-performers.md")
    }

    /// Hot data: the vault, or NOWHERE. Never the NAS, and — since 2026-08-05 —
    /// never Application Support either.
    ///
    /// Two corrections, in order, and the second is the one that has teeth.
    ///
    /// FIRST: this data was moved to the NAS for durability and moved back for
    /// physics. Faces, cached pages and thumbnails are asked for inside view
    /// bodies, thousands of times to draw one page, and a stat over SMB costs
    /// ~100x a local one. The vault keeps the durability argument alive — one
    /// file, encrypted, that can be backed up or carried — without paying
    /// network latency to draw a thumbnail.
    ///
    /// SECOND: this used to fall back to Application Support when no vault was
    /// open, which quietly made the whole feature optional. The threat model is
    /// somebody logged in as you, stopped by the PIN, who then opens
    /// Application Support to find out what is in the collection — and the
    /// scan cache alone is 328 titles with their cast in the search blob. A
    /// fallback means that pile rebuilds itself the moment the vault is closed.
    ///
    /// So: no vault, no derived data. Callers get nil and must cope — which
    /// they had to anyway, since `available` set the same rule for a sleeping
    /// NAS. The gate in `DVDtoMP4App` means a running app has a vault open;
    /// nil is for the headless automation harness, which has no passphrase and
    /// is welcome to run without caches.
    ///
    /// What is NOT in here is the per-film data — metadata.md, covers,
    /// rip-choices.json, the scan records. Those are read once per project, not
    /// once per frame, they travel with the film (ADR 0001), and keeping them
    /// there is what makes losing the vault cost a folder re-read rather than
    /// 328 disc reads.
    private static func fast(_ name: String, legacy: String) -> URL? {
        Vault.folder(name)
    }

    /// Where a store used to live, in the clear. Read ONLY by `VaultMigration`,
    /// which moves it inside and deletes the original. Nothing in the running
    /// app may write here — that is the whole point.
    static func legacyLocal(_ name: String) -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                      in: .userDomainMask,
                                                      appropriateFor: nil, create: false)
        else { return nil }
        return base.appendingPathComponent("DVDtoMP4/\(name)", isDirectory: true)
    }

    /// Is the library reachable? Every caller has a local fallback, because a
    /// NAS that is asleep must degrade rather than fail.
    static var available: Bool {
        guard let root else { return false }
        return FileManager.default.fileExists(atPath: root.path)
    }
}

extension ProjectLayout {
    /// Which project a file inside the library belongs to.
    ///
    /// Exact rather than heuristic: a project is a direct child of a library
    /// root, or of a "!"-prefixed collection inside one, and the app already
    /// knows its roots. Walking up looking for a marker folder would guess.
    /// `roots` is injectable so the self-test can exercise this without the
    /// app's real settings. The harness runs as a plain binary, so
    /// AppSettings reads a different UserDefaults domain and comes back empty
    /// — the guard below would have made every assertion vacuous.
    static func projectFolder(containing url: URL,
                              roots rootURLs: [URL]? = nil) -> URL? {
        let roots = (rootURLs ?? AppSettings.shared.libraryRoots).map(\.standardizedFileURL.path)
        guard !roots.isEmpty else { return nil }
        var candidate = url.standardizedFileURL
        // Ten is far more than any real layout (project/Source/disc/file is
        // four) and stops a symlink loop from spinning.
        for _ in 0..<10 {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return nil }
            if roots.contains(parent.path) { return candidate }
            let grandparent = parent.deletingLastPathComponent()
            let name = parent.lastPathComponent
            if roots.contains(grandparent.path),
               name.hasPrefix("!") || name.hasPrefix("~") {
                return candidate
            }
            candidate = parent
        }
        return nil
    }

    /// Superseded versions of a project's metadata.md, kept with the project.
    static func historyFolder(of project: URL) -> URL {
        metadataFolder(of: project).appendingPathComponent("History", isDirectory: true)
    }

    /// Decoded frames for one disc's title, in the folder this layout has
    /// always said they belong in — `Metadata/Assets/`, whose own comment
    /// reads "Generated imagery inside it: chapter thumbnails, frame grabs"
    /// and which was empty in all 321 projects while 85 MB sat on the Mac.
    static func chapterFrames(of project: URL, disc: String, title: Int) -> URL {
        assetsFolder(of: project)
            .appendingPathComponent("chapters", isDirectory: true)
            .appendingPathComponent("\(safe(disc))-t\(title)", isDirectory: true)
    }
}

#if DEBUG
extension LibraryStore {
    static func selfTest() {
        // The project resolver is the piece everything else hangs off: get it
        // wrong and one film's frames land in another film's folder.
        //
        // Roots are injected, not read from settings — the harness has its own
        // UserDefaults domain, so reading the real ones would return empty and
        // every assertion below would pass by never running.
        let root = URL(fileURLWithPath: "/Volumes/DVD/DVDISO", isDirectory: true)
        let roots = [root]
        func project(_ path: String) -> String? {
            ProjectLayout.projectFolder(containing: root.appendingPathComponent(path),
                                        roots: roots)?.lastPathComponent
        }

        assert(project("Coastline 10/Source/COASTLINE_10/NR10.ISO") == "Coastline 10",
               "a disc three levels down still names its project")
        assert(project("Coastline 10/NR10.ISO") == "Coastline 10")
        assert(project("Coastline 10/VIDEO_TS") == "Coastline 10")

        // A collection member is one level deeper and its parent is NOT a
        // root. Without the "!" rule this returns the COLLECTION, which files
        // all seven films' frames into one folder keyed by title number —
        // River Road 2 and River Road 3 would overwrite each other.
        assert(project("! River Road/River Road 2/Source/RVR2.ISO") == "River Road 2",
               "a collection member is the project, not the collection")
        assert(project("! River Road/River Road 3/Source/WAA3.ISO") == "River Road 3")

        // The library root itself is nobody's project, and neither is a
        // collection folder with nothing under it.
        assert(ProjectLayout.projectFolder(containing: root, roots: roots) == nil)
        // Nor is anything outside the library — that falls back to local.
        assert(ProjectLayout.projectFolder(
            containing: URL(fileURLWithPath: "/tmp/elsewhere/x.iso"), roots: roots) == nil)

        // Favourites parse the same whether the file is Markdown or the plain
        // list it used to be — somebody editing it by hand writes either.
        let parsed = ProjectMetadataService.parseFavorites("""
        # Favorite Performers

        Edit freely.

        - Nadia Frost
        * Lena Vale
        Amy Rennick
        <!-- a comment -->
        """)
        assert(parsed == ["Nadia Frost", "Lena Vale", "Amy Rennick"], "\(parsed)")
        assert(ProjectMetadataService.parseFavorites("Nadia Frost\nLena Vale\n")
               == ["Nadia Frost", "Lena Vale"], "a plain list still reads")

        // Two discs in one project keep their frames apart, and two titles do
        // too — the bug this replaced put title 1 of both discs in one folder.
        let project = root.appendingPathComponent("Harbour Lights 6")
        let one = ProjectLayout.chapterFrames(of: project, disc: "SS_DISC_ONE", title: 1)
        let two = ProjectLayout.chapterFrames(of: project, disc: "SS_DISC_TWO", title: 1)
        assert(one != two, "each disc gets its own frames")
        assert(one != ProjectLayout.chapterFrames(of: project, disc: "SS_DISC_ONE", title: 2))
        assert(one.path.contains("Metadata/Assets/chapters"), one.path)
        // A slash in a disc name must not escape the folder.
        assert(!ProjectLayout.chapterFrames(of: project, disc: "a/../../b", title: 1)
            .path.contains(".."))
    }
}
#endif
