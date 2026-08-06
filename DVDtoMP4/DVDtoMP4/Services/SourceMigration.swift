import Foundation

// Giving every disc its own folder.
//
//   Source/HARBOUR_LIGHTS_06_DISC_ONE.ISO      →  Source/HARBOUR_LIGHTS_06_DISC_ONE/
//   Source/HARBOUR_LIGHTS_6_DISC_TWO.ISO           HARBOUR_LIGHTS_06_DISC_ONE.ISO
//                                                 MKV/            (Masters land here)
//                                             Source/HARBOUR_LIGHTS_6_DISC_TWO/
//                                                 …
//
// Two discs in one flat `Source/` have nowhere to keep their Masters apart —
// `Source/MKV/` would mix both discs' titles into one pile with no way to tell
// which came from where. A folder per disc is the smallest structure that
// makes "this Master came from that Original" a fact about the filesystem
// rather than a naming convention someone has to maintain.
//
// This runs ONLY inside Organize. Never on scan, never on view, never in the
// background: moving a user's files is something they asked for by pressing a
// button, not something that happens while they are looking at a folder.
//
// It is safe to run twice, and it is a rename — same volume, so a 7 GB ISO
// moves instantly instead of being copied across the network.
enum SourceMigration {

    struct Result {
        var moved: [String] = []
        var problems: [String] = []
        /// Old → new location of every Original that moved, so callers can
        /// follow anything keyed by the old path.
        var relocations: [(from: URL, to: URL)] = []
        var didAnything: Bool { !moved.isEmpty || !problems.isEmpty }
    }

    /// Put every disc in `sources` into its own folder under the project's
    /// `Source/`. Discs already in one are left exactly where they are.
    static func run(project: URL, sources: [DVDSource]) -> Result {
        var result = Result()
        let fm = FileManager.default
        guard let sourceRoot = ["Source", "Sources", "source"]
            .map({ project.appendingPathComponent($0, isDirectory: true) })
            .first(where: { fm.fileExists(atPath: $0.path) })
        else { return result }

        for source in sources {
            // Already has its own folder — the disc's parent is not `Source/`
            // itself. Nothing to do, and nothing to undo on a second run.
            let parent = ProjectLayout.discFolder(of: source)
            guard parent.standardizedFileURL == sourceRoot.standardizedFileURL else { continue }
            // A disc outside this project's Source/ (root ISO, nested folder)
            // is not ours to reorganise here.
            guard source.url.path.hasPrefix(sourceRoot.path) else { continue }
            // Loose VIDEO_TS files sitting directly in `Source/` make the
            // SOURCE the Source folder itself (ProjectLayout.discFolder returns
            // source.url for .looseVideoTS), so the guard above passes and the
            // move becomes Source → Source/<name>/Source: a folder into its own
            // descendant. It fails, but only after createDirectory has left an
            // empty <name>/ behind to be puzzled over later.
            //
            // Skipping is also the right answer, not just the safe one. This
            // layout can only ever hold ONE disc — a second one's VIDEO_TS.IFO
            // would collide — so there is no collision to solve, and
            // ProjectLayout.masterFolder already puts the Masters in
            // Source/<name>/MKV/ without the Original moving. Shifting 7 GB of
            // VOBs over SMB would buy nothing.
            guard source.url.standardizedFileURL != sourceRoot.standardizedFileURL else { continue }

            let name = ProjectLayout.discFolderName(of: source, in: project)
            guard !name.isEmpty else { continue }
            let discFolder = sourceRoot.appendingPathComponent(name, isDirectory: true)
            // The Original keeps its own filename; only its address changes.
            let destination = discFolder.appendingPathComponent(source.url.lastPathComponent)

            if fm.fileExists(atPath: destination.path) {
                // Something is already there under the same name. Refuse
                // rather than overwrite — this is the user's only copy.
                result.problems.append("\(source.url.lastPathComponent): "
                                       + "\(name)/ already holds a file with that name")
                continue
            }
            do {
                try fm.createDirectory(at: discFolder, withIntermediateDirectories: true)
                try fm.moveItem(at: source.url, to: destination)
                // The move itself creates fresh "._" twins on an SMB share —
                // the organize script's sidecar sweep already ran, so these
                // would be left behind at both ends.
                AppleDouble.strip(destination)
                AppleDouble.strip(discFolder)
                AppleDouble.strip(source.url)
                result.moved.append("\(source.url.lastPathComponent) → \(name)/")
                result.relocations.append((from: source.url, to: destination))
            } catch {
                result.problems.append("\(source.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return result
    }
}

#if DEBUG
extension SourceMigration {
    /// Runs against real folders in a temp directory: the rules here are about
    /// what is on disk, so asserting on strings would prove nothing.
    static func selfTest() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("srcmig-selftest-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("Source", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try? fm.createDirectory(at: source, withIntermediateDirectories: true)

        let discOne = source.appendingPathComponent("SET_DISC_ONE.ISO")
        let discTwo = source.appendingPathComponent("SET_DISC_TWO.ISO")
        try? Data("one".utf8).write(to: discOne)
        try? Data("two".utf8).write(to: discTwo)

        let sources = [DVDSource(kind: .iso, url: discOne), DVDSource(kind: .iso, url: discTwo)]
        let first = run(project: root, sources: sources)
        assert(first.moved.count == 2, "both discs move into their own folder")
        assert(first.problems.isEmpty)
        let movedOne = source.appendingPathComponent("SET_DISC_ONE/SET_DISC_ONE.ISO")
        assert(fm.fileExists(atPath: movedOne.path), "the Original keeps its filename")
        assert(!fm.fileExists(atPath: discOne.path), "and is a move, not a copy")

        // Running organize twice must not shuffle anything a second time.
        let again = run(project: root, sources: [DVDSource(kind: .iso, url: movedOne)])
        assert(!again.didAnything, "a disc already in its own folder is left alone")

        // A name collision is refused, never overwritten.
        let clash = source.appendingPathComponent("SET_DISC_ONE.ISO")
        try? Data("different disc, same name".utf8).write(to: clash)
        let third = run(project: root, sources: [DVDSource(kind: .iso, url: clash)])
        assert(third.moved.isEmpty && third.problems.count == 1, "collision is reported, not resolved")
        assert((try? Data(contentsOf: movedOne)) == Data("one".utf8), "the file already there is untouched")

        // The layout rule the whole thing rests on: Masters land in the same
        // place whether or not the Original has been moved yet, and NEVER in
        // Source/MKV, where this library already keeps scene masters that are
        // waiting on an MP4.
        //
        // Compared as PATHS, not URLs: appendingPathComponent(isDirectory: true)
        // leaves a trailing slash, so two URLs naming the same folder are not
        // `==`. That mismatch is a property of URL, not of the layout.
        func masters(_ source: DVDSource) -> String {
            ProjectLayout.masterFolder(of: source, in: root).standardizedFileURL.path
        }
        assert(masters(DVDSource(kind: .iso, url: movedOne))
               == source.appendingPathComponent("SET_DISC_ONE/MKV").path)
        assert(masters(DVDSource(kind: .iso, url: clash))
               == source.appendingPathComponent("SET_DISC_ONE/MKV").path,
               "an un-migrated disc still gets its own master folder")
        assert(masters(DVDSource(kind: .iso, url: movedOne))
               != source.appendingPathComponent("MKV").path,
               "never the folder scene masters awaiting an MP4 live in")
        let looseVTS = DVDSource(kind: .videoTSFolder,
                                 url: source.appendingPathComponent("VIDEO_TS"))
        assert(masters(looseVTS)
               == source.appendingPathComponent("\(root.lastPathComponent)/MKV").path,
               "a VIDEO_TS tree with no filename is named by its project")

        // VOBs loose in Source/ make the disc BE the Source folder, and the
        // move became Source → Source/<project>/Source — a folder into its own
        // descendant. It failed noisily and left an empty <project>/ behind.
        let bare = root.appendingPathComponent("bare-vts-\(UUID().uuidString)", isDirectory: true)
        let bareSource = bare.appendingPathComponent("Source", isDirectory: true)
        try? fm.createDirectory(at: bareSource, withIntermediateDirectories: true)
        try? Data("ifo".utf8).write(to: bareSource.appendingPathComponent("VIDEO_TS.IFO"))
        let loose = run(project: bare, sources: [DVDSource(kind: .looseVideoTS, url: bareSource)])
        assert(!loose.didAnything, "nothing to move, and nothing to warn about")
        assert(fm.fileExists(atPath: bareSource.appendingPathComponent("VIDEO_TS.IFO").path),
               "the disc stays exactly where it was")
        assert(!fm.fileExists(atPath: bareSource.appendingPathComponent(bare.lastPathComponent).path),
               "no empty disc folder left behind")
        // And the Masters still get a per-disc home without the VOBs moving,
        // which is why skipping the move costs nothing.
        assert(ProjectLayout.masterFolder(of: DVDSource(kind: .looseVideoTS, url: bareSource),
                                          in: bare).standardizedFileURL.path
               == bareSource.appendingPathComponent("\(bare.lastPathComponent)/MKV").path)
    }
}
#endif
