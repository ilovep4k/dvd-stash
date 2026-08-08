import SwiftUI

// Detail pane for a selected library project ("DVD Project"): cover art +
// parsed facts up top, then the folder structure mirrored Finder-style — one
// section per real subfolder (Source, Scenes, Screens, …), folders nest via
// disclosure triangles, and clicking a file previews it in the right panel
// (which replaces the Activity log while a preview is open).
struct ProjectDetailView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let project: DVDProject

    /// Half-turns of the case, signed: right arrow winds forward, left arrow
    /// back. Parity decides which side faces you, so pressing the same arrow
    /// twice keeps turning the same way instead of unwinding.
    @State private var flipTurns = 0
    private var showingBackCover: Bool { flipTurns % 2 != 0 }
    /// Rename-folder alert (the fourth action tile).
    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmRescan = false
    /// The split Organize offered, awaiting a look at it.
    @State private var splitPlan: CollectionSplit.Plan?
    /// Organize was pressed on a folder that is already organized — pick what
    /// to re-do rather than doing all four again.
    @State private var showRerunPicker = false
    /// The IAFD scene breakdown popover.
    @State private var showBreakdown = false

    /// Faces shown before the list is folded. Two rows of four in the poster's
    /// column — everything under the cast here is a button, and a disc with a
    /// thirty-name cast would push them off the bottom of the window.
    private static let castRowLimit = 8
    @State private var expandedCast = false
    @State private var showMen = false
    /// Bumped when the project snapshot lands, so the page redraws with the
    /// sizes it could not cheaply have on first paint.
    @State private var snapshotVersion = 0
    /// Title picked in the disc row's selector (nil = the disc's main feature).
    @State private var pickedTitle: Int?
    /// The disc's full title list, collapsed by default — most of the time the
    /// selector above it is all anyone needs.
    @State private var showTitles = false
    /// Live session behind the Detected Scenes cards, so their frame arrows
    /// keep what they decode.
    @State private var plannedSession: ChapterRipSession?
    /// Organize button: the gradient sweep phase and its hover state.
    @State private var organizeHover = false
    /// Pointer over the poster — reveals the flip arrows.
    @State private var coverHover = false
    /// The title is being edited in place (it renames the folder on commit).
    @State private var editingTitle = false
    /// "Undo Rip" asks first — it moves every scene cut out of the project.
    @State private var undoRipConfirm = false
    /// Whether to show titles marked as junk (ignored).
    @AppStorage("showJunkTitles") private var showJunkTitles = false

    var body: some View {
        Group {
            // Until the folder reads are in memory this draws a skeleton, so
            // the click lands instantly instead of waiting on a handful of SMB
            // round trips inside the body.
            if viewModel.warmProjects.contains(project.folderURL) {
                content
            } else {
                ProjectSkeleton()
            }
        }
        .task(id: project.folderURL) { viewModel.warmUp(project) }
    }

    /// Two columns, after the page this was copied from: who and what on the
    /// left, what is actually ON THE DISC on the right.
    ///
    /// The split is the point, not decoration. The left column answers "what
    /// is this" — cover, title, facts, cast — and stops changing; the right is
    /// the work, and it is the column you scroll. Stacked full width, the
    /// answer to "where is scene 4" sat below a screenful of artwork.
    ///
    /// Under `twoColumnWidth` it collapses back to one stack. A 300 pt column
    /// beside a 300 pt column is two unreadable columns.
    private static let twoColumnWidth: CGFloat = 820
    private static let identityWidth: CGFloat = 300

    private var content: some View {
        GeometryReader { geo in
            ScrollView {
                Group {
                    if geo.size.width >= Self.twoColumnWidth {
                        HStack(alignment: .top, spacing: 16) {
                            identityColumn
                                .frame(width: Self.identityWidth)
                            contentColumn
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            header
                            castSection
                            contentColumn
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // A title pick belongs to the disc it was made on.
        .onChange(of: project.id) { pickedTitle = nil; expandedCast = false }
        .task(id: project.id) { plannedSession = makePlannedSession() }
        // One batched walk before the page asks its hundreds of small
        // questions. Off the main thread, and the page is correct without it —
        // it just talks to the NAS all the way down instead, at ~5 ms a stat.
        .task(id: project.folderURL) {
            let folder = project.folderURL
            await Task.detached(priority: .userInitiated) {
                _ = ProjectSnapshot.take(folder)
            }.value
            snapshotVersion &+= 1
        }
    }

    /// LEFT: the artwork, and the things you DO to the whole project.
    ///
    /// Nothing that describes the disc lives here any more — title, pills,
    /// facts and cast all moved right, where the width is. What is left is a
    /// poster and one column of controls, so the four organize tiles get to be
    /// 2×2 instead of four slivers in a 300 pt row.
    /// The artwork is 85% of its column, and the 15% it gives back is what the
    /// cast sits in. `performerRow` lays out four faces across "in the poster's
    /// column" — at full 300 pt width the poster left it nothing to sit under,
    /// which is how the cast ended up at the foot of the right column and then,
    /// when it was moved, in `wideHeader` — a view this layout never renders.
    /// Two header systems, and the cast was living in the wrong one.
    private static let identityArt: CGFloat = 255

    private var identityColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Centred: the artwork is narrower than its column now, and left
            // against the edge it read as misaligned with the cast grid under
            // it rather than as a deliberate margin.
            coverColumn(width: Self.identityArt)
                .frame(maxWidth: .infinity, alignment: .center)
            // Under the poster, which is where a cast list belongs — it
            // describes the box, not the work. It spent a while beside the
            // title where the width was, and read as a strip of faces attached
            // to nothing. Capped at two rows so the buttons below stay on
            // screen; see `castRowLimit`.
            castSection
                .frame(width: Self.identityArt)
                .frame(maxWidth: .infinity, alignment: .center)
            // Same width as the artwork above it, so the column reads as one
            // block rather than a poster with a wider slab under it.
            organizeButton
                .frame(width: Self.identityArt)
                .frame(maxWidth: .infinity, alignment: .center)
            taskGrid
                .frame(width: Self.identityArt)
                .frame(maxWidth: .infinity, alignment: .center)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            viewModel.verifyFieldCadence(for: project)
            // The disc already told us its titles once. Read that back before
            // the page decides this project has never been scanned — for the
            // nested Disc 1/ Disc 2/ projects too, or their scenes are missing
            // from the shelf until somebody scans each one by hand.
            viewModel.adoptStoredScansIfNeeded(project)
            for disc in project.discs { viewModel.adoptStoredScansIfNeeded(disc) }
        }
    }

    /// RIGHT: what this disc IS, then what it carries.
    /// Order: title/pills/facts → CAST → SOURCE → SCENES → IMAGES → Files last.
    private var contentColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                editableTitle
                releaseFacts
                metadataPills.padding(.top, 4)
            }
            metadataIssueBanner
            noBreakdownBanner
            // Cast lives under the poster in `identityColumn`. The narrow
            // layout still renders it here — see `content`.
            scenesSection
            toolsSection
            imagesSection
            detectedScenesSection
            folderSections
            // Source last but one: it is a reference now, not a starting
            // point. Everything it answers — which disc, which titles — you
            // look up occasionally; the scenes are what you came for, so they
            // take the place directly under the pills.
            if project.source != nil {
                sourceSection
            }
            rootFilesSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Tools

    /// Things you do to a project occasionally, on purpose.
    ///
    /// Not in the Scenes header with Tidy and Encode: those act on the section
    /// they sit in and are usually a response to something the page is already
    /// telling you. These two are errands. Giving them a box of their own is
    /// what stops the Scenes header growing a seventh small button nobody can
    /// find twice.
    private var toolsSection: some View {
        sectionBox("Tools") {
            VStack(alignment: .leading, spacing: 0) {
                toolRow(title: "Scene Breakdown",
                        detail: hasSceneBreakdown
                            ? "Correct what the source got wrong. Deleting a scene moves the rest up."
                            : "Nothing scraped yet — Find Metadata brings a breakdown in.",
                        symbol: "list.bullet.rectangle",
                        button: "Edit…",
                        // The page this breakdown was scraped FROM, opened in
                        // the app's own browser rather than Safari — checking
                        // a name against the source is the reason to look, and
                        // that is a glance, not a context switch.
                        //
                        // Only when metadata.md actually records a source URL.
                        // A button that sometimes leads nowhere is worse than
                        // one that is absent when there is nowhere to go.
                        secondary: breakdownSourceURL == nil ? nil : "Open Source Page",
                        secondaryAction: {
                            if let url = breakdownSourceURL {
                                viewModel.openMetadataPage(project, at: url)
                            }
                        }) {
                    viewModel.activeBreakdownEditor = project
                }
                Divider().padding(.vertical, 10)
                toolRow(title: "Contact Sheets",
                        detail: "One sheet per scene in Screens/, rebuilt to match the plan. "
                            + "Scenes that no longer exist have theirs retired to the recycle bin.",
                        symbol: "square.grid.3x3",
                        button: viewModel.contactSheetSyncing.contains(project.folderURL)
                            ? "Building…" : "Generate",
                        busy: viewModel.contactSheetSyncing.contains(project.folderURL)) {
                    viewModel.syncContactSheets(for: project)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    /// The page the scene breakdown came from, when metadata.md records one.
    ///
    /// `sourceURL` is the IAFD page; `sourceLinks` carries the others. Both
    /// are checked because a project can have a breakdown from either, and
    /// the useful thing is "show me where this came from", not "show me IAFD".
    private var breakdownSourceURL: URL? {
        guard let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
        else { return nil }
        // The credits page first — that IS where a breakdown comes from.
        if let iafd = meta.sourceURL, let url = URL(string: iafd) { return url }
        // Otherwise whatever source this file records. Read out of `fields`
        // by prefix, the same way the link pills enumerate them, so a site
        // added later needs no change here.
        let prefix = ProjectMetadataService.sourceLinkPrefix
        return meta.fields
            .filter { $0.key.hasPrefix(prefix) }
            .sorted { $0.key < $1.key }
            .compactMap { URL(string: $0.value) }
            .first
    }

    private func toolRow(title: String, detail: String, symbol: String,
                         button: String, busy: Bool = false,
                         secondary: String? = nil,
                         secondaryAction: @escaping () -> Void = {},
                         action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if busy { ProgressView().controlSize(.small) }
            // Left of the primary and NOT to the shared width: it is an aside,
            // and giving it the same slab would make the row read as two
            // equal choices.
            if let secondary {
                Button(secondary, action: secondaryAction)
                    .buttonStyle(.link)
                    .font(.caption)
            }
            // One width for every tool button, matching the tiles under the
            // poster. Sized to their labels they were a ragged right edge —
            // "Edit…" next to "Building…" — in a row that is already mostly
            // whitespace between the sentence and the button.
            Button(button, action: action)
                .frame(width: Self.toolButtonWidth)
                .disabled(busy)
        }
        // The description is prose. Left to fill the window it ran to one
        // line at 1600 pt, which is a paragraph you track across with a
        // finger; the button ended up somewhere off to the right on its own.
        .frame(maxWidth: 720, alignment: .leading)
    }

    /// Same as a task tile in the column beside it, so the two read as the
    /// same kind of control rather than two different ideas about buttons.
    private static let toolButtonWidth: CGFloat = (identityArt - 6) / 2

    // MARK: - Folder structure (Finder-style)

    /// Directories that do NOT get a section of their own.
    ///
    /// `source` renders inside the Source section. `metadata` is the app's own
    /// bookkeeping — scan records, scenes.json, scraped assets — and a section
    /// listing it said nothing the Files browser below doesn't already show,
    /// while colliding by name with the Metadata section underneath it.
    /// Scenes folders are rendered by `scenesSection` and `imagesSection` instead.
    private static let sourceDirNames: Set<String> = ["source", "sources", "metadata"]

    /// Every folder in the project, minus the ones a section of their own
    /// already covers.
    private var allSubdirectories: [URL] {
        FileTreeView.children(of: project.folderURL)
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .filter { !Self.sourceDirNames.contains($0.lastPathComponent.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Folders that read as pictures — `Screens`, `Images`, and this library's
    /// older `Pics`/`Photos` spellings, per `sectionTitle(for:)`.
    ///
    /// Derived here and EXCLUDED below by identity, so the two lists cannot
    /// disagree. They briefly did: the exclusion matched every folder titled
    /// "Images" while the section rendered only `Screens/`, so a project whose
    /// pictures lived in `Pics/` showed neither a grid nor a file list — the
    /// folder simply stopped existing on the page.
    private var imageDirectories: [URL] {
        allSubdirectories.filter { sectionTitle(for: $0) == "Images" }
    }

    private var subdirectories: [URL] {
        let images = Set(imageDirectories)
        return allSubdirectories
            .filter { !DVDLibraryScanner.isScenesFolder($0) }
            .filter { !images.contains($0) }
    }

    /// Section headers match the DVD title size at the top of the pane. The
    /// stage check marks moved off the header and onto the section each one
    /// actually describes — Scanned belongs to Source, Metadata to Metadata.
    /// `accessory` rides at the far right of the section's header row. A
    /// section's own action belongs on its title line, not buried under its
    /// content where it reads as one more item in the list.
    private func sectionBox(_ title: String, done: Bool? = nil, folder: URL? = nil,
                            accessory: AnyView? = nil,
                            @ViewBuilder content: () -> some View) -> some View {
        GroupBox {
            content()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.title2.bold())
                if let done {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(done ? Color.green : Color.secondary)
                        .font(.body)
                        .help(done ? "\(title): done" : "\(title): not yet")
                }
                // Straight to this section's folder in Finder.
                if let folder {
                    OpenInFinderButton(folder: folder)
                }
                if let accessory {
                    Spacer(minLength: 12)
                    accessory
                }
            }
            .padding(.bottom, 2)
        }
    }

    /// Pics/photos/screens folders all read as "Images" in the section header
    /// (the real folder name stays in the file tree and on disk).
    private func sectionTitle(for dir: URL) -> String {
        // The rule lives in ProjectLayout because the web viewer asks it too,
        // and a second copy of it has already made a `Pics/` folder vanish
        // from this page entirely.
        if ProjectLayout.isImagesFolder(dir.lastPathComponent) { return "Images" }
        // A marked folder reads as Scenes whatever it is called on disk.
        if DVDLibraryScanner.isScenesFolder(dir) { return "Scenes" }
        return dir.lastPathComponent
    }

    private var folderSections: some View {
        ForEach(subdirectories, id: \.self) { dir in
            let isScenes = DVDLibraryScanner.isScenesFolder(dir)
            sectionBox(sectionTitle(for: dir), folder: dir) {
                VStack(alignment: .leading, spacing: 6) {
                    if isScenes {
                        HStack {
                            Text("Preview frames are read from the video — nothing is stored here")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            // Folders ripped before the cache still hold the
                            // old JPGs and macOS's ._ sidecars; this says how
                            // many before it removes any of them.
                            let junk = viewModel.clutter(in: dir)
                            if junk.sidecars.count + junk.thumbs.count > 0 {
                                Button {
                                    viewModel.tidyFolder(dir, in: project)
                                } label: {
                                    Label("Tidy \(junk.sidecars.count + junk.thumbs.count) File\(junk.sidecars.count + junk.thumbs.count == 1 ? "" : "s")",
                                          systemImage: "sparkles")
                                }
                                .controlSize(.small)
                                .help("Delete \(junk.sidecars.count) macOS ._ sidecar(s) and \(junk.thumbs.count) in-folder thumbnail(s) — previews move to the local cache first")
                            }
                            // The MP4 leg: rips stop at lossless MKV, and the
                            // shelf copy is encoded here on demand.
                            // Masters still sitting in Scenes/ — the layout
                            // predates Source/MKV.
                            let strays = FileTreeView.children(of: project.scenesFolder)
                                .filter { $0.pathExtension.lowercased() == "mkv" }
                            if !strays.isEmpty {
                                Button {
                                    viewModel.restructureProject(project)
                                } label: {
                                    Label("Move \(strays.count) to Source/MKV", systemImage: "arrow.down.doc")
                                }
                                .controlSize(.small)
                                .help("Scenes/ is the finished shelf — lossless masters belong in Source/MKV beside the disc")
                            }
                            // Counted off FileTreeView's cached listings, NOT
                            // MP4EncodeService.pending — that does a fresh
                            // directory read plus a fileExists per master, and
                            // this sits inside a ForEach body that re-runs on
                            // every render. The view only needs a number;
                            // encodeToMP4 re-checks for real before queueing.
                            let encoded = Set(FileTreeView.children(of: project.scenesFolder)
                                .filter { $0.pathExtension.lowercased() == "mp4" }
                                .map { $0.deletingPathExtension().lastPathComponent })
                            let waiting = FileTreeView.children(of: project.masterFolder)
                                .filter { $0.pathExtension.lowercased() == "mkv" }
                                .filter { !encoded.contains($0.deletingPathExtension().lastPathComponent) }
                            if !waiting.isEmpty {
                                Button {
                                    viewModel.encodeToMP4(project)
                                } label: {
                                    Label("Encode \(waiting.count) to MP4", systemImage: "cpu")
                                }
                                .controlSize(.small)
                                .help("Queue every master without an MP4 yet — encoded here with your HandBrake preset")
                            }
                            Button {
                                viewModel.planSceneRenames(for: project)
                            } label: {
                                Label(viewModel.sceneRenameBusy ? "Matching…" : "Rename from Breakdown",
                                      systemImage: "textformat.abc")
                            }
                            .controlSize(.small)
                            .disabled(viewModel.sceneRenameBusy)
                            .help("Match each file's \"Scene N\" to the scene breakdown and rename it to the library convention")
                        }
                    }
                    FileTreeView(directory: dir)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            // Any folder can BE the scenes folder — the rips in this library
            // are as often in "110_natural_10" as in "Scenes".
            .contextMenu {
                Button(isScenes ? "Unmark as Scenes Folder" : "Mark as Scenes Folder") {
                    viewModel.markScenesFolder(dir, in: project, marked: !isScenes)
                }
                .disabled(["scenes", "exported", "exported scenes"]
                    .contains(dir.lastPathComponent.lowercased()))
            }
        }
    }

    /// The project's actual folder — folders and files, carets to expand.
    /// It used to list only the files sitting at the root, which meant the
    /// section called "Files" wasn't showing the folder at all.
    private var rootFilesSection: some View {
        // Read from the cache. The walk that fills it is a recursive SMB
        // traversal and runs off the main actor — see countClutter. Doing it
        // here froze the window on every redraw of this page.
        let junk = viewModel.clutterCount(of: project) ?? 0
        return sectionBox("Files", folder: project.folderURL,
                          accessory: junk == 0 ? nil : AnyView(
            Button {
                viewModel.tidyProject(project)
            } label: {
                Label("Remove \(junk) Hidden File\(junk == 1 ? "" : "s")",
                      systemImage: "sparkles")
            }
            .controlSize(.small)
            .help("macOS ._ sidecars and .DS_Store, anywhere under this project. Markers that do a "
                  + "job are never touched: .no-encode, .dvdtomp4-scenes, .folder_updated.txt.")
        )) {
            ProjectFilesBrowser(root: project.folderURL, project: project)
                .padding(4)
        }
        .task(id: project.folderURL) { viewModel.countClutter(of: project) }
    }

    // MARK: - Header
    // Compact: covers side by side up top, DVD title DIRECTLY UNDER the
    // cover art, one meta line, badges, then the action buttons.

    /// Poster on the left; everything else is one column beside it — title,
    /// pills, release facts + cast, then Organize with the four tiles under it.
    private var header: some View {
        // Wide: poster left, everything else beside it. Narrow (a phone-width
        // pane, or the window squeezed): the poster shrinks and the blocks
        // stack — title and facts, then Organize and its tiles — so nothing
        // has to survive in a 120 pt column.
        ViewThatFits(in: .horizontal) {
            wideHeader
            narrowHeader
        }
        .onAppear {
            viewModel.verifyFieldCadence(for: project)
        }
    }

    private static let posterColumn: CGFloat = 240
    private static let posterArt: CGFloat = 204

    private var wideHeader: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 12) {
                coverColumn(width: Self.posterArt)
                Spacer(minLength: 0)
            }
            .frame(width: Self.posterColumn)
            VStack(alignment: .leading, spacing: 10) {
                editableTitle
                releaseFacts
                metadataPills
                Spacer(minLength: 0)
                Color.clear.frame(height: coverDotsHeight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var narrowHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            coverColumn(width: 150)
                .frame(maxWidth: .infinity, alignment: .center)
            editableTitle
            releaseFacts
            metadataPills
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The title IS the folder name — not a parsed-out fragment of it — so
    /// editing it here renames the folder on disk. Everything downstream reads
    /// that name: the metadata search, the organize script, rip filenames.
    @ViewBuilder
    private var editableTitle: some View {
        if editingTitle {
            TextField("Folder name", text: $renameText)
                .textFieldStyle(.plain)
                .font(.system(size: 26, weight: .bold))
                .onSubmit {
                    editingTitle = false
                    viewModel.renameProject(project, to: renameText)
                }
                .onExitCommand { editingTitle = false }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // Blurring every picture and leaving "Harbour 2" set in
                // 26 pt bold across the top is half a curtain. The eye hides
                // the name too — tapping it to rename still shows the real
                // one, because that is a deliberate act.
                Text(blurCovers ? "DVD Title" : project.folderURL.lastPathComponent)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(blurCovers ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        renameText = project.folderURL.lastPathComponent
                        editingTitle = true
                    }
                    .help("Click to rename — this is the folder name, and it drives the metadata search, the organize script and rip filenames")
                renameMenu
            }
        }
    }

    /// The rename menu beside the title: edit it by hand, or take the name a
    /// site gave this release. Each option spells out the exact folder name it
    /// would produce — the title segment from the site, this library's
    /// " - Performers - tags" suffix kept as-is.
    private var renameMenu: some View {
        let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
        // One option per site that recorded a title, discovered from the
        // metadata rather than named here — a build shipping only an IMDb
        // scraper offers "Rename to IMDb …" with no code change.
        let prefix = ProjectMetadataService.sourceTitlePrefix
        let suggestions: [(site: String, title: String)] = (meta?.fields ?? [:])
            .filter { $0.key.hasPrefix(prefix) }
            .compactMap { key, value in
                guard let title = renameSuggestion(from: value) else { return nil }
                return (String(key.dropFirst(prefix.count)), title)
            }
            .sorted { $0.site.localizedStandardCompare($1.site) == .orderedAscending }
        return Menu {
            // Where the folder glyph beside the title used to be. An icon that
            // only says "this is a folder" spends the most valuable spot on
            // the page saying something the whole app already implies; the
            // thing worth having there is the ability to go and open it.
            Button("Open in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([project.folderURL])
            }
            Divider()
            Button("Rename Folder…") {
                renameText = project.folderURL.lastPathComponent
                editingTitle = true
            }
            if !suggestions.isEmpty { Divider() }
            ForEach(suggestions, id: \.site) { suggestion in
                Button("Rename to \(suggestion.site) “\(suggestion.title)”") {
                    viewModel.renameProject(project, to: suggestion.title)
                }
            }
            if suggestions.isEmpty {
                Divider()
                Text("No site title yet — Find Metadata records one")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Rename this folder")
    }

    /// Studio · Year, directly under the title, in one line.
    ///
    /// It was a four-row labelled table — Studio, Released, UPC, Category.
    /// UPC is a barcode nobody reads off a screen and Category repeats what
    /// the tag pills already say, and the full release date buys nothing over
    /// the year when the year is what anybody actually cites. What is left is
    /// the byline: who made it, and when. The studio filters the library on
    /// click, like every other clickable fact on this page.
    @ViewBuilder
    private var releaseFacts: some View {
        let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
        let studio = meta?.studio ?? meta?.fields["Studio"] ?? ""
        let year = Self.releaseYear(meta)
        if studio.isEmpty, year.isEmpty {
            Text("No release details yet — Find Metadata fills these in.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                if !studio.isEmpty {
                    Button {
                        viewModel.librarySearch = studio
                    } label: {
                        Text(blurCovers ? "Studio" : studio)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(blurCovers ? "Studio" : "Show everything from \(studio)")
                }
                if !studio.isEmpty, !year.isEmpty {
                    Text("·").foregroundStyle(.tertiary)
                }
                if !year.isEmpty {
                    Text(year).foregroundStyle(.secondary)
                }
            }
            .font(.title3)
            .lineLimit(1)
        }
    }

    /// Four digits out of whatever the sources called the release date —
    /// "06/2006", "Jun 22 2006" and "2006" all have to answer the same.
    static func releaseYear(_ meta: MovieMetadata?) -> String {
        if let meta, meta.year > 0 { return String(meta.year) }
        for key in ["Released", "Year", "Production Year"] {
            guard let value = meta?.fields[key] else { continue }
            if let found = value.range(of: #"(19|20)\d{2}"#, options: .regularExpression) {
                return String(value[found])
            }
        }
        return ""
    }

    /// The IAFD scene list, straight out of metadata.md.
    private func breakdownPopover(_ scenes: [SceneCredit]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Scene Breakdowns")
                .font(.headline)
            ForEach(scenes, id: \.number) { scene in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(scene.number)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 16, alignment: .trailing)
                    Text(scene.detail ?? scene.femalePerformer)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 260, maxWidth: 420, alignment: .leading)
    }

    /// The folder name this project would have if its title came from a site:
    /// the site's title, then whatever the folder already carried after the
    /// first " - " (performers, 60fps, disc numbers — this library's own
    /// convention, which the app parses cast and tags back out of). nil when
    /// the site has no title or the folder already matches it.
    private func renameSuggestion(from siteTitle: String?) -> String? {
        guard let siteTitle = siteTitle?.trimmingCharacters(in: .whitespaces),
              !siteTitle.isEmpty else { return nil }
        let folder = project.folderURL.lastPathComponent
        let suffix = folder.range(of: " - ").map { String(folder[$0.lowerBound...]) } ?? ""
        let proposed = (siteTitle + suffix)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: " -")
        return proposed == folder ? nil : proposed
    }

    /// Who the page credits: the folder-name performers plus IAFD's female
    /// cast, deduped, with anyone IAFD knows to be male dropped from both.
    private var castNames: [String] {
        let credited = ProjectMetadataService.read(projectFolder: project.folderURL)?
            .allPerformers ?? []
        // Credited men, plus anyone a person marked male who the file never
        // credited at all. Without the second half, marking a name that came
        // from the scan rather than metadata.md moved it nowhere: it wasn't in
        // `credited`, so it neither left this list nor joined the men's.
        var male = Set(credited.filter { !$0.female }.map { $0.name.lowercased() })
        male.formUnion(PerformerStore.shared.manualGenders.filter { !$0.value }.keys)
        var seen = Set<String>()
        return (project.performers + credited.filter(\.female).map(\.name)).filter {
            let key = $0.lowercased()
            return !male.contains(key) && seen.insert(key).inserted
        }
    }

    /// The credited men, in credit order.
    ///
    /// They were dropped from the page outright — a filter, not a section — so
    /// a disc whose memorable name is a man showed a cast list he wasn't in,
    /// and re-gendering somebody by mistake looked like deleting them. They
    /// come after the women because that is how these credits read, not
    /// instead of them.
    private var maleCastNames: [String] {
        let credited = ProjectMetadataService.read(projectFolder: project.folderURL)?
            .allPerformers ?? []
        let manual = PerformerStore.shared.manualGenders
        var seen = Set<String>()
        // Credited men first, then anyone else on the disc a person has marked
        // male — otherwise "Set as Male" on an uncredited name moved him out of
        // Starring and into nothing.
        let names = credited.filter { !$0.female }.map(\.name)
            + project.performers.filter { manual[$0.lowercased()] == false }
        return names.filter { seen.insert($0.lowercased()).inserted }
    }

    /// Exported MP4 scenes — vertical rows with 8 still frames, metadata, and
    /// controls. Masters that owe an MP4 are noted separately. Actions (Tidy,
    /// Encode, Rename) live on the section header.
    @ViewBuilder
    private var scenesSection: some View {
        let exportedFiles = project.exportedScenes
        // Saved chapter marks count as having scenes. They used not to, so a
        // project you had just finished marking up showed no Scenes section at
        // all until something was ripped — the work existed and the page said
        // it didn't.
        if !exportedFiles.isEmpty || !project.masterScenes.isEmpty
            || !TitleScenes.allSaved(in: project).isEmpty {
            // Read the versions so the section repaints when a heart is
            // clicked, and again when the file snapshot lands — both are
            // plain caches that observe nothing.
            let _ = viewModel.sceneRecordsVersion
            let _ = snapshotVersion
            let favourites = SceneStore.favourites(project: project.folderURL)

            // Compute the actions that will go in the header.
            let junk = viewModel.clutter(in: project.scenesFolder)
            let strays = FileTreeView.children(of: project.scenesFolder)
                .filter { $0.pathExtension.lowercased() == "mkv" }
            let encoded = Set(FileTreeView.children(of: project.scenesFolder)
                .filter { $0.pathExtension.lowercased() == "mp4" }
                .map { $0.deletingPathExtension().lastPathComponent })
            let waiting = FileTreeView.children(of: project.masterFolder)
                .filter { $0.pathExtension.lowercased() == "mkv" }
                .filter { !encoded.contains($0.deletingPathExtension().lastPathComponent) }

            let headerAccessory = AnyView(
                HStack(spacing: 8) {
                    if junk.sidecars.count + junk.thumbs.count > 0 {
                        Button {
                            viewModel.tidyFolder(project.scenesFolder, in: project)
                        } label: {
                            Label("Tidy \(junk.sidecars.count + junk.thumbs.count)",
                                  systemImage: "sparkles")
                        }
                        .controlSize(.small)
                        .help("Delete macOS ._  sidecars and cached thumbnails — previews move to the local cache first")
                    }
                    if !strays.isEmpty {
                        Button {
                            viewModel.restructureProject(project)
                        } label: {
                            Label("Move \(strays.count) to Source/MKV", systemImage: "arrow.down.doc")
                        }
                        .controlSize(.small)
                        .help("Scenes/ is the finished shelf — lossless masters belong in Source/MKV beside the disc")
                    }
                    if !waiting.isEmpty {
                        Button {
                            viewModel.encodeToMP4(project)
                        } label: {
                            Label("Encode \(waiting.count) to MP4", systemImage: "cpu")
                        }
                        .controlSize(.small)
                        .help("Queue every master without an MP4 yet — encoded here with your HandBrake preset")
                    }
                    // The one thing you come to this section to DO, so it is
                    // the one button that looks like a button. Rename from
                    // IAFD moved out — it is a once-per-library errand, and it
                    // was sitting where the everyday action belongs.
                    Button {
                        editMainTitleScenes()
                    } label: {
                        // Named for what it opens. "Edit Scenes" describes the
                        // outcome; the tool you get is the chapter picker, and
                        // saying so is the difference between finding it and
                        // hunting for it.
                        Text("Edit Scenes (Chapters)")
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .disabled(mainTitle == nil)
                    .help(mainTitle == nil
                          ? "Scan the disc first — there are no titles to mark up yet"
                          : "Open the Scene Ripper on this disc's main title")
                }
            )

            sectionBox("Scenes", done: project.isExported, folder: project.scenesFolder,
                      accessory: headerAccessory) {
                VStack(alignment: .leading, spacing: 12) {
                    savedVideosGrid
                    // Only files the grid does NOT already show. Every scene
                    // cut by this app has a card up there, so rendering the
                    // old rows underneath as well listed each one twice —
                    // once as a poster and once as a filename. What is left
                    // here is exports from before rip-choices.json existed,
                    // which have no card and would otherwise vanish.
                    let carded = Set(TitleScenes.allSaved(in: project).compactMap(\.scene.file))
                    let orphans = exportedFiles.filter { !carded.contains($0) }
                    if !orphans.isEmpty {
                        scenesRowsView(files: orphans, favourites: favourites)
                    }
                    if project.awaitingExport {
                        Text("\(project.masterScenes.count) master(s) still owe an MP4 — "
                             + "open one to send it to the encoder")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if !project.masterScenes.isEmpty {
                        HStack(spacing: 8) {
                            Button("Undo Rip — bin \(project.masterScenes.count) scene MKV\(project.masterScenes.count == 1 ? "" : "s")…") {
                                undoRipConfirm = true
                            }
                            Text("Keeps the whole-title master, so re-cutting costs an ffmpeg copy, not another disc pass.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
    }

    /// Everything marked on this project's discs, as a shelf of videos.
    ///
    /// This is what replaced the list of titles. A title is where a video came
    /// from; it is not how anybody looks for one. So the disc's titles are a
    /// picker in the Source banner — the place you go to MAKE something — and
    /// what you have made lives here, whatever title it came off and whatever
    /// kind it is: scenes, bonus scenes, BTS, interviews, trailers, the menu.
    ///
    /// Two shelves, though, not one. Scenes and bookends were mixed into a
    /// single grid in chapter order, so an Intro sat between scene 1 and
    /// scene 2 — the thing you came for interleaved with the thing you ignore
    /// nine visits in ten. Scenes keep their own numbering; the rest sort by
    /// what someone actually goes looking for (`SavedScene.extraRank`).
    @ViewBuilder
    private var savedVideosGrid: some View {
        let saved = TitleScenes.allSaved(in: project)
        let scenes = saved.filter { !$0.scene.isExtra }
        let extras = saved.filter { $0.scene.isExtra }
            .sorted { $0.scene.extraRank < $1.scene.extraRank }
        // One listing of Screens/, not a `fileExists` per card per redraw:
        // that folder is on the NAS, where a stat is 0.08 ms and a SwiftUI
        // body is asked far more often than anyone means it to be.
        let sheets = contactSheets(for: saved)
        VStack(alignment: .leading, spacing: 14) {
            videoGrid(scenes, sheets: sheets)
            if !extras.isEmpty {
                // Only labelled when there is something to tell apart. On a
                // disc that is all scenes, a lone "Extras" heading over
                // nothing is noise.
                if !scenes.isEmpty {
                    Text("Extras")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                videoGrid(extras, sheets: sheets)
            }
        }
    }

    /// Which scenes have a contact sheet on disk, and those sheets in shelf
    /// order so the lightbox's arrow keys walk the scenes and nothing else.
    ///
    /// Screens/ also holds catalog.sh's own output, and paging from scene 3
    /// into a menu grab is not what "step through the scenes" means.
    private func contactSheets(
        for saved: [(disc: DVDProject, scene: SavedScene, title: HandBrakeTitle)]
    ) -> (byScene: [String: URL], ordered: [URL]) {
        let present = Set(FileTreeView.children(of: project.screensFolder)
            .map(\.lastPathComponent))
        var byScene: [String: URL] = [:]
        var ordered: [URL] = []
        for entry in saved {
            let url = SceneContactSheet.url(project: entry.disc, title: entry.title.index,
                                            group: entry.scene.group)
            guard present.contains(url.lastPathComponent) else { continue }
            byScene[entry.scene.id] = url
            ordered.append(url)
        }
        return (byScene, ordered)
    }

    /// Grey → orange → green, in the order the work happens. Orange is the
    /// same "owes an MP4" the Scene sheet and the encode backlog already use,
    /// so a master reads the same wherever you meet it.
    private func deliveryColour(_ delivery: SavedScene.Delivery) -> Color {
        switch delivery {
        case .onDisc: .secondary
        case .master: .orange
        case .finished: .green
        }
    }

    private func deliveryHelp(_ delivery: SavedScene.Delivery) -> String {
        switch delivery {
        case .onDisc: "Marked, not ripped — it still only exists as MPEG-2 on the disc"
        case .master: "Lossless master. It still owes an MP4 before it's a deliverable"
        case .finished: "Finished MP4 on the shelf"
        }
    }

    @ViewBuilder
    private func videoGrid(_ entries: [(disc: DVDProject, scene: SavedScene,
                                        title: HandBrakeTitle)],
                           sheets: (byScene: [String: URL], ordered: [URL])) -> some View {
        if !entries.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)],
                      alignment: .leading, spacing: 14) {
                ForEach(entries, id: \.scene.id) { entry in
                    savedSceneCard(entry.scene, of: entry.disc, title: entry.title,
                                   sheet: sheets.byScene[entry.scene.id],
                                   allSheets: sheets.ordered)
                }
            }
        }
    }

    /// Vertical rows of exported scenes, ordered by scene number first.
    private func scenesRowsView(files: [URL], favourites: Set<String>) -> some View {
        let sorted = sortScenes(files)
        // Read once for the whole list, not once per row — this takes a lock.
        let favouriteCast = PerformerStore.shared.preferredNames
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(sorted, id: \.self) { file in
                SceneRowView(file: file, project: project,
                           favourite: favourites.contains(file.lastPathComponent),
                           // The OTHER way a scene is a favourite: credited to
                           // somebody starred. Derived from the filename and
                           // never written — the Favourite Scenes grid has
                           // always counted these, but the row itself showed a
                           // hollow heart, so the same scene was a favourite in
                           // one place and not in the other.
                           favouriteVia: FavoriteScenes.creditedFavorite(
                                file.lastPathComponent, favorites: favouriteCast),
                           onEdit: { viewModel.openSceneDetails(file, in: project) })
            }
        }
    }

    /// Real numbered scenes first (kind == .scene), then secondary (featurette/other).
    private func sortScenes(_ files: [URL]) -> [URL] {
        files.sorted { a, b in
            let aNum = SceneRename.sceneNumber(from: a.lastPathComponent)
            let bNum = SceneRename.sceneNumber(from: b.lastPathComponent)
            let aKind = SceneKind.propose(filename: a.lastPathComponent)
            let bKind = SceneKind.propose(filename: b.lastPathComponent)

            // Real scenes (kind == .scene) first.
            if (aKind == .scene) != (bKind == .scene) {
                return aKind == .scene
            }
            // Within each group, sort by scene number if present.
            if let anum = aNum, let bnum = bNum { return anum < bnum }
            if aNum != nil { return true }  // Number wins over no number
            // Fall back to name.
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    /// The scenes of this DVD, whether or not a file exists for one yet.
    ///
    /// A scene becomes real when somebody defines it, not when ffmpeg finishes
    /// writing it — so every saved scene gets a card, badged with where it
    /// currently lives: still on the Disc, a lossless MKV master, or a finished
    /// MP4. Saved scenes now live UNDER the title they came off, in the Source
    /// section — see `titleBlock`. A section of its own could tell you a scene
    /// existed but not which title produced it, which is the one thing you need
    /// to know to go and change it.
    ///
    /// The frames those rows draw come from the same cache the detector fills,
    /// so this only makes sure it isn't empty.
    @ViewBuilder
    private var detectedScenesSection: some View {
        let planned = plannedScenes
        if !planned.groups.isEmpty, planned.thumbs.isEmpty {
            Color.clear
                .frame(height: 0)
                .task(id: project.folderURL) {
                    if let title = planned.title {
                        viewModel.generateFrames(for: project, title: title)
                    }
                }
        }
    }

    /// A frame that SHOWS the scene.
    ///
    /// Not the scene's first frame: the detector finds scenes by their
    /// fade-in, so a scene's opening frame is black almost by definition, and
    /// a row of black rectangles tells you nothing about five different
    /// scenes. The brightest already-decoded frame inside the scene is the one
    /// with something in it, and it costs no new decoding — these frames are
    /// all on disk from detection.
    private func posterChapter(_ group: ChapterGroup, in thumbs: [Int: ChapterThumb]) -> Int {
        let inScene = group.range.compactMap { chapter in thumbs[chapter].map { (chapter, $0.yavg) } }
        guard let brightest = inScene.max(by: { $0.1 < $1.1 }) else { return group.range.lowerBound }
        return brightest.0
    }

    /// Images section: thumbnail grid of Screens/ folder (or similarly-named
    /// images folder). Lazy-loads one folder at a time; clicking opens images
    /// in the lightbox. Subfolders appear as drill-in tiles.
    @ViewBuilder
    /// A grid per picture folder — whatever this project happens to call them.
    ///
    /// Empty ones still get their box. A folder that exists and is empty and a
    /// folder that does not exist are different facts, and the page is the
    /// only place either is visible.
    private var imagesSection: some View {
        ForEach(imageDirectories, id: \.self) { folder in
            sectionBox(sectionTitle(for: folder), folder: folder) {
                ImageGridView(directory: folder)
                    .padding(4)
            }
        }
    }

    /// The saved scene plan for the disc's main title, with each scene's first
    /// chapter frame (already on disk from the detector — nothing is decoded
    /// to draw this).
    private var plannedScenes: (title: HandBrakeTitle?, groups: [ChapterGroup],
                                thumbs: [Int: ChapterThumb], session: ChapterRipSession?) {
        // The session is held in @State, not rebuilt per draw: the frame
        // arrows on each card scrub through it, and a session rebuilt on every
        // redraw would throw away the decoded frame the moment it arrived.
        guard let session = plannedSession,
              let source = project.source ?? project.discs.compactMap(\.source).first
        else { return (nil, [], [:], nil) }
        return (session.title, session.groups,
                ChapterThumbnailService.cached(source: source.url, titleIndex: session.title.index),
                session)
    }

    /// Build the session for whichever title has a saved scene plan.
    ///
    /// Deliberately not "the main feature": a plan saved on title 2 used to
    /// vanish from this page entirely, because the check ran against the main
    /// feature and stopped there. Preference order is main feature, then
    /// longest — but a title is only considered if somebody actually marked it
    /// up, so the section shows the work that exists rather than the title the
    /// scanner guessed at.
    // ponytail: one session, so a disc with plans on two titles shows the
    // first. Two-title plans aren't a thing in this library yet.
    private func makePlannedSession() -> ChapterRipSession? {
        guard let scan = project.scan else { return nil }
        let ordered = scan.titles.sorted { a, b in
            if (a.index == scan.mainFeature) != (b.index == scan.mainFeature) {
                return a.index == scan.mainFeature
            }
            return a.duration > b.duration
        }
        guard let title = ordered.first(where: {
            RipChoicesStore.load(folder: project.folderURL,
                                 disc: project.activeChoicesDisc, title: $0.index)?
                .boundaries.isEmpty == false
        }) else { return nil }
        return ChapterRipSession(project: project, title: title)
    }

    /// What exists on disk for a scene number: the finished MP4 wins, the
    /// lossless master is the fallback, nothing means it's still only a plan.
    /// Matched on "Scene N" the same way the IAFD rename does, so it survives
    /// whatever performer ended up in the name.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func sceneFormat(_ number: Int) -> String? {
        let needle = "scene \(number)"
        func has(_ ext: String, in dir: URL) -> Bool {
            FileTreeView.children(of: dir).contains {
                $0.pathExtension.lowercased() == ext
                    && $0.deletingPathExtension().lastPathComponent.lowercased()
                        .range(of: needle + #"(\D|$)"#, options: .regularExpression) != nil
            }
        }
        if has("mp4", in: project.scenesFolder) { return "MP4" }
        if has("mkv", in: project.masterFolder) || has("mkv", in: project.scenesFolder) { return "MKV" }
        return nil
    }

    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func openPlannedScenes(_ title: HandBrakeTitle?) {
        guard let title else { return }
        viewModel.previewFile = nil
        viewModel.openChapterPicker(project: project, title: title)
    }

    /// An automatic lookup that came back empty, said so, and stopped. This is
    /// the app's whole job, so it stays on the project until somebody acts —
    /// no modal, because organize runs as a queue and a browser popping open
    /// mid-batch would hijack the machine.
    @ViewBuilder
    private var metadataIssueBanner: some View {
        if let issue = viewModel.metadataIssues[project.folderURL] {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Metadata needs you")
                        .font(.callout.weight(.semibold))
                    Text(issue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                FindMetadataMenu(project: project) { Text("Find Metadata") }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                Button("Dismiss") {
                    viewModel.clearMetadataIssue(project.folderURL)
                }
            }
            .padding(12)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(.orange.opacity(0.35), lineWidth: 1))
        }
    }

    /// Directly under the poster, in the poster's own column — which is what
    /// `performerRow`'s four-across grid is sized for. In the narrow layout it
    /// goes full width instead, because four 38 pt faces do not fit a 150 pt
    /// column.
    @ViewBuilder
    private var castSection: some View {
        // Men count towards "is there a cast" now that they are shown. A disc
        // credited entirely to men had no Starring box at all.
        if !castNames.isEmpty || !maleCastNames.isEmpty {
            let scenes = ProjectMetadataService.read(projectFolder: project.folderURL)?.scenes ?? []
            sectionBox("Starring", accessory: scenes.isEmpty ? nil : AnyView(
                Button("Scene Breakdowns (\(scenes.count))") {
                    showBreakdown = true
                }
                .buttonStyle(.link)
                .popover(isPresented: $showBreakdown, arrowEdge: .bottom) {
                    breakdownPopover(scenes)
                }
                .help("The scene list pulled from the credits site")
            )) {
                performerRow
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
            }
        }
    }

    /// Metadata pills: source layout, measured fps class, the header's own
    /// claim, name tags. Every pill filters the library on click.
    private var metadataPills: some View {
        FlowRow(spacing: 6) {
                tagPill(project.sourceBadge,
                        term: project.source?.kind == .iso ? "iso" : "video_ts",
                        help: "Source layout — click to filter the library")
                if let fps = project.fpsClass {
                    tagPill(fps, term: fps,
                            tint: fps == "60fps" ? .green : nil,
                            help: project.fieldCadence != nil
                                ? "Measured from the pixels (\(project.fieldCadenceDetail ?? ""))"
                                : "Guessed from disc headers — verifying on view…")
                }
                if let scanClass = project.scanClass {
                    tagPill(scanClass == "interlaced" ? "Interlaced" : "Progressive",
                            term: scanClass,
                            tint: scanClass == "interlaced" ? .orange : nil,
                            help: "What the disc header claims — headers lie; trust the fps pill")
                }
                if project.fieldCadence == "telecine" {
                    Text("Film 24p")
                        .font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                        .help("Telecined film — 3:2 pulldown; deinterlacing adds no new motion")
                }
                // Where this project sits in the pipeline. MKV masters are
                // source material; the MP4 is the deliverable, so a folder
                // with masters and no MP4s is unfinished work.
                if project.isExported {
                    tagPill("Exported", term: "exported", tint: .green,
                            help: "\(project.exportedScenes.count) MP4 scene(s) — click to find everything finished")
                } else if project.awaitingExport {
                    tagPill("Needs MP4", term: "needs-mp4", tint: .orange,
                            help: "\(project.masterScenes.count) master(s) ripped, none transcoded yet — click to find every project waiting on an encode")
                }
                if project.isOrganized {
                    Text("Organized")
                        .font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.green.opacity(0.18), in: Capsule())
                        .help("Folder follows the Source/Scenes/Screens layout")
                }
            ForEach(project.tags, id: \.self) { tag in
                tagPill(tag, term: tag.lowercased())
            }
            // Straight back to the pages this metadata came from. One pill per
            // recorded source, labelled by whichever installed scraper claims
            // the host — no site is named in this file.
            let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
            let linkPrefix = ProjectMetadataService.sourceLinkPrefix
            let links = (meta?.fields ?? [:])
                .filter { $0.key.hasPrefix(linkPrefix) }
                .map { (site: String($0.key.dropFirst(linkPrefix.count)), url: $0.value) }
                .sorted { $0.site.localizedStandardCompare($1.site) == .orderedAscending }
            ForEach(links, id: \.site) { link in
                linkPill(link.site, url: link.url)
            }
        }
    }

    /// A pill that opens the source page it names.
    @ViewBuilder
    private func linkPill(_ label: String, url: String) -> some View {
        if let target = URL(string: url) {
            Link(destination: target) {
                HStack(spacing: 3) {
                    Text(label)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .bold))
                }
                .font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.blue.opacity(0.18), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(url)
        }
    }

    /// THE button: organize → scan → find metadata, one press, and it names
    /// the step it is on while it runs. Full width under the cover + facts.
    private var organizeButton: some View {
        Group {
            // Busy the moment a status exists, not only once the pipeline has
            // reached this project. runFullOrganize sets one synchronously, so
            // the press registers in the same frame instead of after the
            // batch's browser-readiness check.
            let step = viewModel.organizeStatus[project.folderURL]
            let pipelineRunning = viewModel.organizePipelineRunning.contains(project.folderURL)
                || step != nil
            Button {
                // A folder holding several films can't be organized into one
                // project — there is only one of everything organize writes.
                // Offer the split first; propose returns nil for every ordinary
                // project and every genuine multi-disc set, so this is silent
                // 318 times out of 321.
                if let plan = CollectionSplit.propose(project: project) {
                    splitPlan = plan
                } else if project.isOrganized {
                    // The second press is a different act from the first —
                    // three of the four steps have already answered, and one
                    // of them overwrites a hand-marked scene plan. Ask.
                    showRerunPicker = true
                } else {
                    viewModel.runFullOrganize(project)
                }
            } label: {
                // Icon above label, exactly like the tiles beside it. It was
                // an icon+text row in headline white, which made the one
                // button that matters look like a different species from the
                // four things it performs.
                VStack(spacing: 5) {
                    if pipelineRunning {
                        ProgressView().controlSize(.small).tint(.white)
                            .frame(height: 20)
                    } else {
                        Image(systemName: allStagesDone
                              ? "checkmark.circle.fill" : "square.stack.3d.up.fill")
                            .font(.title3)
                            .frame(height: 20)
                    }
                    Text(pipelineRunning ? "Organizing…" : "Organize")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .padding(.horizontal, 4)
                .background(Self.organizeBlue.opacity(organizeHover ? 1 : 0.92),
                            in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // allowsHitTesting, not .disabled: SwiftUI dims a disabled plain
            // button, so the whole time it was working the one button doing
            // the work looked switched off. It still can't be pressed twice.
            .allowsHitTesting(!pipelineRunning)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.15)) { organizeHover = hovering }
            }
            .help(project.isOrganized
                  ? "Already organized — asks which steps to re-do"
                  : "Organize the folder, scan the disc, and find metadata — automatically")

            // The running commentary belongs under the button, not inside it.
            // "Moving discs, videos and images into place" set in headline
            // white across a gradient could only end as "Moving discs, videos
            // and images into pla…" — the step names are sentences, and the
            // button is 300 pt wide. Down here it is small, grey, and has room
            // to say the whole thing.
            if let step, pipelineRunning {
                Text(step)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
                    .animation(.easeInOut(duration: 0.15), value: step)
            }
        }
    }

    /// Blue, with a highlight band that slides across it — brighter and wider
    /// on hover, so the button lights up under the pointer.
    /// Deep blue-violet. Flat, and it stays flat: the gradient it replaces
    /// carried a highlight band on a repeatForever animation, which is a
    /// thing that runs on every project page for as long as one is open.
    static let organizeBlue = Color(red: 0.16, green: 0.14, blue: 0.55)


    /// Everything you can do to the whole disc, one tile each.
    ///
    /// Two kinds sit here and they look identical on purpose: the four
    /// Organize steps, which tick as the pipeline does them, and standalone
    /// errands that Organize never runs. From the outside "a job I can start
    /// on this disc" is one idea, and splitting them across the page by which
    /// code path happens to own them is a distinction only the code cares
    /// about. They are NOT OrganizeStep cases — adding them there would make
    /// Organize run them.
    private var taskGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 2),
                  alignment: .leading, spacing: 6) {
            ForEach(ConversionViewModel.OrganizeStep.allCases) { step in
                StepTile(step: step,
                         running: isRunning(step),
                         done: isDone(step),
                         partial: isPartial(step),
                         partialNote: partialNote(step),
                         progress: viewModel.organizeProgress[project.folderURL] ?? 0,
                         action: { run(step) })
                    .disabled(disabled(step))
            }
        }
        .alert("Rename Folder", isPresented: $showRename) {
            TextField("Folder name", text: $renameText)
            Button("Rename") { viewModel.renameProject(project, to: renameText) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The folder name drives everything — title, metadata search, organize — so fixing a typo here fixes them all.")
        }
        // Went missing with actionGrid, which owned this chain. The button
        // that sets undoRipConfirm survived, so Undo Rip has been flipping a
        // flag nothing observed.
        .confirmationDialog("Undo this rip?", isPresented: $undoRipConfirm) {
            Button("Bin \(project.masterScenes.count) Scene MKV\(project.masterScenes.count == 1 ? "" : "s")",
                   role: .destructive) {
                viewModel.undoChapterRip(project)
            }
            Button("Keep Them", role: .cancel) { }
        } message: {
            Text("Moves every scene cut to the recycle bin, restorable for "
                 + "\(RecycleBin.purgeAfterDays) days. The whole-title master stays where "
                 + "it is, so re-marking the chapters and cutting again costs an ffmpeg "
                 + "copy — the disc is not read a second time.")
        }
        .sheet(item: $splitPlan) { plan in
            CollectionSplitSheet(
                plan: plan,
                onSplit: { viewModel.splitIntoCollection(plan) },
                onOrganizeAnyway: { viewModel.runFullOrganize(project) })
        }
        .sheet(isPresented: $showRerunPicker) {
            // isDone(.scenes) reads rip-choices.json. Only reached when the
            // sheet is actually presented, so it stays out of the page's body.
            OrganizeRerunSheet(project: project,
                               hasScenePlan: isDone(.scenes),
                               onRun: { viewModel.runFullOrganize(project, plan: $0) })
        }
        .confirmationDialog("Scan this disc again?", isPresented: $confirmRescan) {
            Button("Scan Again") { viewModel.scanSource(of: project, force: true) }
            Button("Keep Existing Scan", role: .cancel) { }
        } message: {
            Text("\(project.title) is already scanned"
                 + (project.scan.map { " — \($0.titles.count) title(s)" } ?? "")
                 + ". Scanning again reads the whole disc from the start, which "
                 + "takes minutes. Only worth it if the disc itself changed.")
        }
    }


    /// Does metadata.md carry a scene breakdown? That is the half a release
    /// lookup can't supply, and the half rip naming depends on.
    private var hasSceneBreakdown: Bool {
        guard project.metadataMD != nil else { return false }
        // Named scenes. Rows that credit nobody are a scene COUNT, and the
        // step this ticks is the one that gets the names.
        return ProjectMetadataService.read(projectFolder: project.folderURL)?
            .hasUsableBreakdown == true
    }

    /// Started but incomplete — drawn as a warning rather than a tick, so
    /// "half the metadata is missing" can't read as "finished".
    private func isPartial(_ step: ConversionViewModel.OrganizeStep) -> Bool {
        step == .metadata && project.metadataMD != nil && !hasSceneBreakdown
    }

    private func partialNote(_ step: ConversionViewModel.OrganizeStep) -> String? {
        guard isPartial(step) else { return nil }
        return "Release details imported, but no scene breakdown was matched — "
             + "rip names come from it. Click to search again or pick the title by hand."
    }

    private func isRunning(_ step: ConversionViewModel.OrganizeStep) -> Bool {
        if step == .scan, project.isScanning { return true }
        return viewModel.organizeStep[project.folderURL] == step
    }

    /// Done means done ON DISK, not just attempted this run — a scan or a
    /// metadata.md from last week still counts.
    ///
    /// There used to be a short-circuit here: if `organizeFinished` recorded
    /// the step as having RUN, the tile ticked regardless of what the step
    /// produced. That is a different claim, and it can only ever turn a
    /// truthful "not done" into a false "done" — every step below has an
    /// observable artifact to check, so a step that ran and produced nothing
    /// was reported as finished. Scan Disc ticked with an empty Source pane.
    private func isDone(_ step: ConversionViewModel.OrganizeStep) -> Bool {
        switch step {
        case .tidy: return project.isOrganized
        case .scan: return project.scan != nil
        // A metadata.md alone is NOT done. The release facts and the scene
        // breakdown come from two different sources, and the first one to
        // answer creates the file — so a checkmark used to appear the moment
        // the release lookup landed, while the scene breakdown (which is what
        // rip names are built from) had silently found nothing. Reporting that
        // as finished is how a project reaches the ripper with no scenes.
        case .metadata: return project.metadataMD != nil && hasSceneBreakdown
        case .scenes:
            guard let scan = project.scan, let main = scan.titles.first(where: { $0.index == scan.mainFeature })
                ?? scan.titles.max(by: { $0.duration < $1.duration }) else { return false }
            return RipChoicesStore.load(folder: project.folderURL,
                                 disc: project.activeChoicesDisc, title: main.index)?
                .boundaries.isEmpty == false
        }
    }

    /// Only the step actually working is unclickable. Disabling all four for
    /// the whole run is what greyed out the ones that had already finished —
    /// and there's a queue now, so a second click can't stack anything.
    private func disabled(_ step: ConversionViewModel.OrganizeStep) -> Bool {
        if isRunning(step) { return true }
        switch step {
        case .scan, .scenes: return project.source == nil && project.discs.isEmpty
        default: return false
        }
    }

    private func run(_ step: ConversionViewModel.OrganizeStep) {
        switch step {
        case .tidy: viewModel.tidyProject(project)
        // Scan Disc used to force a rescan the moment one existed, silently
        // spending another full disc pass on an answer already on file. Ask.
        case .scan:
            if project.scan != nil {
                confirmRescan = true
            } else {
                viewModel.scanSource(of: project)
            }
        case .metadata: viewModel.metadataBrowserService = nil
                        viewModel.activeMetadataBrowser = project
        case .scenes: viewModel.detectScenesAndOpen(project)
        }
    }

    /// Cover art, left of everything. One side at a time: dots below say how
    /// many there are and which one this is, and hovering the poster brings
    /// up arrows over its edges.
    @ViewBuilder
    private func coverColumn(width: CGFloat) -> some View {
        let front = project.coverFront
        let back = project.coverBack
        let sides = [front, back].compactMap { $0 }
        VStack(spacing: coverDotsSpacing) {
            // The case turns on its spine: front until edge-on, back after,
            // with the light sliding across the artwork and the shadow
            // pulling in as it goes.
            ZStack {
                coverImage(front, width: width)
                    .opacity(showingBackCover ? 0 : 1)
                coverImage(back ?? front, width: width)
                    // Pre-rotated, or the back would read mirrored.
                    .rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
                    .opacity(showingBackCover ? 1 : 0)
            }
            .modifier(CoverFlip(angle: Double(flipTurns) * 180))
            .overlay {
                if sides.count > 1, coverHover {
                    HStack {
                        coverArrow("chevron.left")
                        Spacer()
                        coverArrow("chevron.right")
                    }
                    .padding(.horizontal, 6)
                }
            }
            .overlay(alignment: .topTrailing) { coverMenu }
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.15)) { coverHover = hovering }
            }
            if sides.count > 1 {
                HStack(spacing: 6) {
                    ForEach(0..<sides.count, id: \.self) { index in
                        let current = index == (showingBackCover ? 1 : 0)
                        Circle()
                            .fill(current ? Color.primary : Color.secondary.opacity(0.35))
                            .frame(width: 7, height: 7)
                            .onTapGesture {
                                // Shortest way round to the side you asked for.
                                let wantsBack = index == 1
                                if wantsBack != showingBackCover { flipCover(by: 1) }
                            }
                    }
                }
                .help(showingBackCover ? "Back cover" : "Front cover")
            }
        }
        .frame(width: width)
    }

    /// The dots hang BELOW the artwork's baseline, so the right column
    /// reserves the same height under its tiles and both bottoms line up.
    private var coverDotsSpacing: CGFloat { 8 }
    private var coverDotsHeight: CGFloat {
        [project.coverFront, project.coverBack].compactMap { $0 }.count > 1
            ? coverDotsSpacing + 7 : 0
    }

    /// One of the hover arrows over the poster — either direction flips it,
    /// since there are only ever two sides.
    private func coverArrow(_ icon: String) -> some View {
        Button {
            flipCover(by: icon == "chevron.left" ? -1 : 1)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(.black.opacity(0.45), in: Circle())
        }
        .buttonStyle(.plain)
        .help("Flip to the \(showingBackCover ? "front" : "back") cover")
    }

    /// Fetch this release's artwork from Adult DVD Marketplace again.
    ///
    /// In the poster's own corner, on hover, because that is where you are
    /// looking when you decide the art is wrong. It runs the SAME headless
    /// Marketplace lookup Organize runs — the new art arrives staged beside
    /// the old one and the existing confirm sheet shows both — so "update"
    /// never means a poster silently swapped with no way back.
    /// The poster's own menu, top-right.
    ///
    /// Always drawn rather than revealed on hover: the previous badge only
    /// existed while the pointer was over the artwork, which makes it
    /// something you find by accident. One item today; it is a menu because
    /// "what can I do to this cover" is going to grow and a second circular
    /// badge beside the first is not a design.
    private var coverMenu: some View {
        let busy = viewModel.coverRefreshing.contains(project.folderURL)
        return Menu {
            Button {
                viewModel.updateArtwork(for: project)
            } label: {
                Label("Update Artwork…", systemImage: "photo.on.rectangle.angled")
            }
            // The hover badge this menu replaced was the only way to reach
            // this, and replacing it left the automatic refresh with no entry
            // point at all.
            Button {
                viewModel.refreshCoverArt(for: project)
            } label: {
                Label(busy ? "Looking…" : "Refresh Covers",
                      systemImage: "arrow.clockwise")
            }
            .disabled(busy)
        } label: {
            Group {
                if busy {
                    ProgressView().controlSize(.small).scaleEffect(0.6).tint(.white)
                } else {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .bold))
                        .rotationEffect(.degrees(90))     // vertical dots
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 26, height: 26)
            .background(.black.opacity(0.55), in: Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(6)
        .help("Artwork and cover actions")
    }

    /// Turn the case over. Slow enough to read as a physical flip — the
    /// shimmer and the shadow are keyed to the angle, so a snappier curve
    /// throws both away.
    private func flipCover(by turns: Int) {
        withAnimation(.easeInOut(duration: 0.65)) { flipTurns += turns }
    }

    /// Performer avatars + names under the DVD title. Pictures come from the
    /// shared PerformerStore (downloaded at IAFD import, backfilled on view);
    /// a missing pic shows a neutral person circle.
    @ViewBuilder
    private var performerRow: some View {
        // The female credits, headline names first. A heart marks a preferred
        // performer.
        //
        // Four across, wrapping downwards, in the poster's column. It was a
        // horizontal scroller at a fixed height — which is a scrollable thing
        // inside a scrollable page, and those fight: you flick at the cast and
        // the page moves, or you reach the bottom of the page and a strip in
        // the middle still has more in it. The page is the only thing that
        // scrolls, so the grid simply gets taller. Names truncate; a face
        // and a first name identify somebody, and a column narrow enough to
        // fit four of them is worth more than a full name on every row.
        //
        // Capped at two rows because everything below it in this column is a
        // button. A disc crediting thirty people would push Organize off the
        // bottom of the window, so the tail is behind "+N more" — which also
        // makes the column one predictable height whatever the disc credits.
        let everyone = castNames
        let shown = expandedCast ? everyone : Array(everyone.prefix(Self.castRowLimit))
        let men = maleCastNames
        // One set, read once — `isFavorite` takes a lock and scans, which is
        // nothing on its own and is still the wrong shape inside a render loop.
        let favorites = PerformerStore.shared.preferredLowercased
        return Group {
            if !everyone.isEmpty || !men.isEmpty {
                let _ = viewModel.headshotsVersion   // re-render when pics land
                VStack(alignment: .leading, spacing: 6) {
                    FlowRow(spacing: 10) {
                        ForEach(shown, id: \.self) { name in
                            faceCell(name, favorites: favorites)
                        }
                    }
                    if everyone.count > Self.castRowLimit {
                        Button(expandedCast ? "Show fewer"
                                            : "+\(everyone.count - Self.castRowLimit) more") {
                            withAnimation(.easeOut(duration: 0.15)) { expandedCast.toggle() }
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                    }
                    // The men, after the women, behind a disclosure.
                    //
                    // They used to be filtered out of the page entirely, which
                    // made "is this the right disc" unanswerable when the man
                    // is the name you remember, and made a mis-gendered woman
                    // look deleted rather than moved.
                    if !men.isEmpty {
                        Divider().padding(.vertical, 2)
                        HStack(spacing: 6) {
                            Button {
                                withAnimation(.easeOut(duration: 0.15)) { showMen.toggle() }
                            } label: {
                                Label("Also Starring (\(men.count))",
                                      systemImage: showMen ? "chevron.down" : "chevron.right")
                                    .font(.caption2)
                            }
                            .buttonStyle(.link)
                            Spacer(minLength: 0)
                            if showMen {
                                Button("Get Pictures") {
                                    viewModel.refreshPerformerPics(for: project)
                                }
                                .buttonStyle(.link)
                                .font(.caption2)
                                .help("Re-read their person page and download any face we don't have")
                            }
                        }
                        if showMen {
                            FlowRow(spacing: 10) {
                                ForEach(men, id: \.self) { name in
                                    faceCell(name, favorites: favorites)
                                }
                            }
                        }
                    }
                }
                .onAppear { viewModel.backfillPerformerPics(for: project) }
            }
        }
    }

    /// One face + name, with the whole performer menu on right-click.
    ///
    /// Most metadata.md files have no gendered cast line, so names fall back to
    /// "show unless we know otherwise". Correcting one here settles that name
    /// across the whole library.
    private func faceCell(_ name: String, favorites: Set<String>) -> some View {
        VStack(spacing: 2) {
            Group {
                if let url = PerformerStore.shared.headshotURL(for: name),
                   let image = CoverThumbs.thumbnail(for: url, maxPixel: 96) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .libraryBlur(width: 38)
                } else {
                    Image(systemName: "person.fill")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 38, height: 38)
            .background(.quaternary)
            .clipShape(Circle())
            .overlay(alignment: .bottomTrailing) {
                if favorites.contains(name.lowercased()) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.pink)
                        .padding(1.5)
                        .background(.background, in: Circle())
                        .help("Favorite performer")
                }
            }
            castNameButton(name, font: .caption2)
                .frame(maxWidth: .infinity)
                .help(name)
        }
        .frame(width: 54)
        .contextMenu { genderMenu(for: name) }
    }

    /// Set a performer's gender by hand. The automatic pass can only settle
    /// names some project already recorded as gendered — anyone who appears
    /// nowhere gendered is unknowable without being told.
    @ViewBuilder
    private func genderMenu(for name: String) -> some View {
        let known = PerformerStore.shared.knownFemale(name)
        let favorite = PerformerStore.shared.isFavorite(name)
        Text(known == nil ? "\(name) — gender unknown"
                          : "\(name) — \(known == true ? "female" : "male")")
        Divider()
        Button(favorite ? "Remove from Favorites" : "Add to Favorites") {
            PerformerStore.shared.setFavorite(name, !favorite)
            viewModel.headshotsVersion &+= 1   // repaint the hearts
            viewModel.log("\(name) \(favorite ? "removed from" : "added to") favorites")
        }
        // Their own page, not a search for their name. The movie page linked
        // it and we kept it, so this opens the right person even when three
        // of them share a name.
        if let link = PerformerStore.shared.iafdLink(name) {
            Button("View Person Page") { NSWorkspace.shared.open(link) }
            Button("Scrape Performer Data") { viewModel.scrapePerformer(name, from: link) }
        }
        Divider()
        Button("Set as Female") { setGender(name, female: true) }
            .disabled(known == true)
        Button("Set as Male (move to Also Starring)") { setGender(name, female: false) }
            .disabled(known == false)
        if known != nil {
            Divider()
            Button("Clear") { setGender(name, female: nil) }
        }
    }

    private func setGender(_ name: String, female: Bool?) {
        PerformerStore.shared.setGender(name, female: female)
        // Cast lists are built during the metadata parse, which is cached, so
        // the correction is invisible until every project re-reads.
        for p in viewModel.projects { ProjectMetadataService.invalidate(p.folderURL) }
        viewModel.headshotsVersion &+= 1
        viewModel.log("\(name) marked \(female == nil ? "unknown" : (female! ? "female" : "male"))")
    }

    private var allStagesDone: Bool {
        project.isOrganized && project.scan != nil && project.metadataMD != nil
    }


    /// A cast name that searches the library for that performer. Clicking the
    /// name already showing narrows to nothing useful, so it toggles off.
    private func castNameButton(_ name: String, font: Font = .caption) -> some View {
        let term = name.lowercased()
        let active = viewModel.librarySearch == term
        return Button {
            viewModel.librarySearch = active ? "" : term
        } label: {
            Text(name)
                .font(font)
                .lineLimit(1)
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help("Show everything with \(name)")
    }

    /// A capsule tag that doubles as a library filter: click to search the
    /// sidebar for its term, click again to clear.
    private func tagPill(_ label: String, term: String,
                         tint: Color? = nil, help: String? = nil) -> some View {
        let active = viewModel.librarySearch == term
        return Button {
            viewModel.librarySearch = active ? "" : term
        } label: {
            Text(label)
                .font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(active ? AnyShapeStyle(Color.accentColor.opacity(0.3))
                            : tint.map { AnyShapeStyle($0.opacity(0.2)) } ?? AnyShapeStyle(.quaternary),
                            in: Capsule())
        }
        .buttonStyle(.plain)
        .help(help ?? "Click to filter the library by \"\(label)\"")
    }

    @AppStorage("blurCovers") private var blurCovers = false

    /// One decode size for cover art everywhere — the detail poster and the
    /// lightbox both read this, so there is a single copy in the cache.
    static let coverPixels: CGFloat = 1400

    /// Case geometry, shared by the art, the flip and the placeholder.
    static let coverCorner: CGFloat = 12
    /// No white case around the sleeve any more. It was meant to read as the
    /// printed insert sitting inside a DVD case, but on screen a white frame
    /// around every cover is just a border — and it fought every dark cover in
    /// the library. Kept as a constant at zero because the flip modifier
    /// computes its corner radius from it.
    static let coverBorder: CGFloat = 0

    @ViewBuilder
    private func coverImage(_ url: URL?, width: CGFloat = 240) -> some View {
        // Downsampled + cached: decoding a full-size cover off the NAS on
        // every layout pass made window resizing crawl.
        // ONE decode, big enough for both views. The poster is 340 pt tall —
        // 680 physical pixels on Retina — and a 420 px decode was being
        // upscaled to fit, which is the softness against the lightbox's
        // full-size copy. Decoding at cover size means the page and the
        // lightbox share the same cached image instead of holding two.
        if let url, let image = CoverThumbs.thumbnail(for: url, maxPixel: Self.coverPixels) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .libraryBlur(width: width)
                .frame(maxWidth: width, maxHeight: width * 1.42)
                .clipShape(RoundedRectangle(cornerRadius: Self.coverCorner, style: .continuous))
                .onTapGesture { viewModel.openLightbox(project.galleryImages, at: url) }
                .help("Click to view full size — arrow keys page through the artwork")
        } else {
            RoundedRectangle(cornerRadius: Self.coverCorner, style: .continuous)
                .fill(.quaternary)
                .frame(width: width, height: width * 1.42)
                .overlay(HeartDiscView().padding(20))
        }
    }

    // MARK: - Metadata

    /// The one thing the old Metadata section said that nothing else did.
    ///
    /// The section itself is gone: its fps and scan facts are the pills at the
    /// top of the page, and metadata.md sat in it purely as a file row the
    /// Files browser below already lists. This warning is different — a
    /// metadata.md with release details and no scene breakdown looks complete
    /// everywhere else, and the omission only surfaces later as rips named
    /// "Scene 3" with nobody in them. So it stays, as a banner, where a warning
    /// belongs.
    @ViewBuilder
    private var noBreakdownBanner: some View {
        if project.metadataMD != nil && !hasSceneBreakdown {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("No scene breakdown matched — rip names come from it. "
                     + "Run Find Metadata again and pick the title by hand.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                FindMetadataMenu(project: project) { Text("Find Metadata") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .controlSize(.small)
            }
            .padding(10)
            .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    // MARK: - Source (titles + chapters)

    private var sourceSection: some View {
        // Discs only. The VIDEO_TS folder tree that used to sit underneath
        // repeated what the disc row already says.
        sectionBox("Source", done: project.scan != nil,
                   folder: existingSourceDirectory ?? project.folderURL) {
            VStack(alignment: .leading, spacing: 8) {
                if project.isScanning {
                    LoadingDiscView(detail: "Reading the disc — up to ~30 s on the NAS")
                } else if let error = project.scanError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if project.scan != nil || !project.additionalSources.isEmpty
                            || !project.discs.isEmpty {
                    // Discs side by side, wrapping when the pane is narrow. A
                    // disc is one line of facts and two verbs; stacking them
                    // full-width made a two-disc set read like two projects.
                    //
                    // In ONE stable order that does not change when the active
                    // disc does. It used to render "the active disc, then the
                    // others", so clicking the second one sent it to the top
                    // and dropped the one you were reading below it. Nothing
                    // moves now: the active disc is the card that is ringed,
                    // the rest sit dimmed exactly where they were.
                    FlowRow(spacing: 10) {
                        ForEach(foldersOwnSources, id: \.url) { source in
                            if source.url == project.source?.url {
                                discRow(for: project)
                            } else {
                                inactiveDiscRow(source)
                            }
                        }
                        // Discs in their own subfolder (Disc 1/, Disc 2/…) are
                        // separate projects with their own choices, so they are
                        // always active — nothing to switch between.
                        ForEach(project.discs) { disc in
                            discRow(for: disc)
                        }
                    }
                } else {
                    Text("Not scanned yet — Scan Disc reads titles and chapters.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let verdict = project.duplicateVerdict {
                    Divider()
                    duplicateSourceRow(verdict)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    /// What the disc-image comparison found out about the VIDEO_TS folder
    /// sitting next to it. The button appears for exactly one verdict: the
    /// folder was read, the image was read, and they are the same disc.
    private func duplicateSourceRow(_ verdict: SourceDuplicate.Verdict) -> some View {
        let icon: String
        let tint: Color
        switch verdict {
        case .duplicate: (icon, tint) = verdict.isSafeToRemove
            ? ("doc.on.doc", .blue) : ("exclamationmark.triangle", .orange)
        case .differs: (icon, tint) = ("checkmark.shield", .secondary)
        case .unreadable: (icon, tint) = ("exclamationmark.triangle", .orange)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(verdict.summary).font(.caption)
                if verdict.isSafeToRemove {
                    Text("Compared file by file inside the image, including the IFO structure. "
                         + "Removing it moves it to the recycle bin for \(RecycleBin.purgeAfterDays) days.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if verdict.isSafeToRemove {
                Button("Remove VIDEO_TS…") { viewModel.binDuplicateVideoTS(of: project) }
                    .help("Move the duplicate folder to the recycle bin — the disc image stays")
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    /// One of the folder's other discs: art, name, and a click to make it the
    /// one being worked on.
    /// Discs sitting in THIS folder, by name, ignoring which one is active.
    ///
    /// Sorted by filename rather than by `allSources`, whose first entry is
    /// the active disc by construction — the whole point is an order that
    /// switching cannot disturb. Subfolder discs are excluded: they render
    /// from their own projects below.
    private var foldersOwnSources: [DVDSource] {
        let nested = Set(project.discs.compactMap(\.source?.url))
        return ((project.source.map { [$0] } ?? []) + project.additionalSources)
            .filter { !nested.contains($0.url) }
            .sorted { $0.url.lastPathComponent
                .localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    private func inactiveDiscRow(_ source: DVDSource) -> some View {
        // Scanning covers every disc in the folder now, so this row can say
        // what's actually on it rather than "switch to me and find out".
        let scan = project.scansBySource[source.url]
        let longest = scan?.titles.max { $0.duration < $1.duration }
        return HStack(spacing: 10) {
            DiscArtView(cover: project.coverFront, size: 46)
                .opacity(0.55)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.url.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                    .frame(maxWidth: 180, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let scan {
                    Text("\(scan.titles.count) title\(scan.titles.count == 1 ? "" : "s")"
                         + (longest.map { " — main \(timeString($0.duration))" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not scanned yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Image(systemName: "arrow.left.arrow.right.circle")
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 10)
        .contentShape(Rectangle())
        .onTapGesture { viewModel.switchActiveDisc(to: source, in: project) }
        .help("Work on \(source.url.lastPathComponent) instead")
    }

    /// The Source/ (or Sources/) directory when the project has one.
    ///
    /// Answered from the project's own cached listing rather than by asking
    /// the filesystem three times. Measured on this NAS: a cold `fileExists`
    /// is 6.6 ms, so the old version spent 20 ms per render of the Source
    /// section probing for folders the listing already named. Warm it was
    /// 1.7 ms, which is still three round trips for a question already
    /// answered on the machine.
    private var existingSourceDirectory: URL? {
        let wanted: Set<String> = ["source", "sources"]
        return FileTreeView.children(of: project.folderURL)
            .first { wanted.contains($0.lastPathComponent.lowercased()) }
    }

    /// The disc itself: art + big name on the left, and on the right a real
    /// popup selector (pre-set to the main feature) with the button that
    /// takes that title into Export Scenes.
    @ViewBuilder
    private func discRow(for disc: DVDProject) -> some View {
        let scan = disc.scan
        let titles = scan?.titles ?? []
        let longest = titles.max { $0.duration < $1.duration }
        let selected = selectedTitle(of: disc)
        // The picker sits BESIDE the disc, left-aligned, not pushed to the far
        // edge by a Spacer. It is the first thing you do in this box, and a
        // control on the opposite side of the pane from the thing it acts on
        // reads as unrelated to it.
        HStack(alignment: .center, spacing: 12) {
            discIdentity(disc, titles: titles, longest: longest)
            if !titles.isEmpty {
                discControls(disc, titles: titles, selected: selected)
            } else if disc.source != nil {
                Button(disc.isScanning ? "Scanning…" : "Scan Disc") {
                    viewModel.scanSource(of: disc)
                }
                .controlSize(.large)
                .disabled(disc.isScanning)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 10)
        // No fill. Source is already a box; a second tinted box inside it read
        // as two containers wrapped around one disc.
        // Only worth ringing when there is something to be active INSTEAD of.
        .overlay {
            if !project.additionalSources.isEmpty {
                RoundedRectangle(cornerRadius: 9).stroke(Color.accentColor, lineWidth: 2)
            }
        }
        // The whole banner is the button. It carries one verb, so making you
        // find the 90 pt of it that happens to be the verb is a puzzle with
        // one answer.
        .contentShape(Rectangle())
        .onTapGesture { openScenes(of: disc, selected: selected) }
    }

    /// Take a title into the Scene Editor. One place, because the banner, the
    /// button on it and (before long) the keyboard all mean the same thing.
    private func openScenes(of disc: DVDProject, selected: HandBrakeTitle?) {
        guard let selected, !selected.chapters.isEmpty else { return }
        viewModel.previewFile = nil
        viewModel.openChapterPicker(project: disc, title: selected)
    }

    /// The disc, as a thing you press play on.
    ///
    /// It used to repeat the DVD's name (which is the page heading, two inches
    /// above) and a "N titles — main 1:56:11" line. Both were answers to
    /// questions the list of titles directly underneath answers better, so
    /// what is left is the artwork, the play button and the disc's own name.
    ///
    /// The name is the FILE's, not the DVD's — the page heading two inches
    /// above already says which film this is, and what this row can't
    /// otherwise tell you is which of the things in Source/ it is. It used to
    /// appear only on multi-disc sets, which made the single-disc row an
    /// anonymous piece of artwork.
    @ViewBuilder
    private func discIdentity(_ disc: DVDProject, titles: [HandBrakeTitle],
                              longest: HandBrakeTitle?) -> some View {
        HStack(spacing: 12) {
            DiscArtPlayButton(cover: disc.coverFront, size: 54) {
                viewModel.playDisc(project: disc)
            }
            Text(disc.source?.url.deletingPathExtension().lastPathComponent ?? disc.displayName)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(2)
                .frame(maxWidth: 180, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Two verbs and a menu. No title picker.
    ///
    /// Picking a title used to be step one, out here, before you could do
    /// anything — which put the choice on the page you look at rather than in
    /// the tool that acts on it. Both destinations already own it: the Scene
    /// Editor has its own title picker at the top, and Play DVD opens the disc
    /// at its menu, where the disc does the choosing. Edit Scenes opens the
    /// main feature, which is the answer nine times in ten, and switching is
    /// one control away once you are in there.
    private func discControls(_ disc: DVDProject, titles: [HandBrakeTitle],
                              selected: HandBrakeTitle?) -> some View {
        HStack(spacing: 8) {
            Button {
                openScenes(of: disc, selected: selected)
            } label: {
                Text("Edit Scenes").lineLimit(1).padding(.horizontal, 4)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .disabled(selected?.chapters.isEmpty != false)
            .help(selected?.chapters.isEmpty == true
                  ? "This title has no chapter marks — nothing to group"
                  : "Open this title's chapters in the Scene Editor")

            // The disc as the disc, menus and all — separate from Edit
            // Scenes, which is about one title's chapters.
            Button {
                viewModel.playDisc(project: disc)
            } label: {
                Label("Play DVD", systemImage: "play.circle").padding(.horizontal, 2)
            }
            .controlSize(.large)
            .help("Open the disc in the player, starting at its menu")

            // Read the disc once, keep every real title locally. After this,
            // scene work costs no disc access at all.
            Menu {
                Button("Rip Masters — every title not marked Junk") {
                    viewModel.ripMasters(of: disc)
                }
                .disabled(disc.scan == nil)
                Button("Rip All Titles to MP4") {
                    if let source = disc.source { viewModel.addJob(from: source.url) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Other things to do with this disc")
        }
    }

    /// The title the selector is showing: the user's pick when it belongs to
    /// this disc, else the main feature (pre-selected, so Export works on the
    /// first click), else the longest title.
    private func selectedTitle(of disc: DVDProject) -> HandBrakeTitle? {
        let titles = disc.scan?.titles ?? []
        if let pickedTitle, let match = titles.first(where: { $0.index == pickedTitle }) {
            return match
        }
        return titles.first { $0.index == disc.scan?.mainFeature }
            ?? titles.max { $0.duration < $1.duration }
    }

    /// "Title 2 (main) — 2:01:34, 23 chapters" — everything needed to pick,
    /// in one menu line. Junk is named as junk here too, so the one place that
    /// still lists every title doesn't imply they are all worth opening.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func titleMenuLabel(_ title: HandBrakeTitle, isMain: Bool,
                                role: TitleRoleChoice?) -> String {
        var label = "Title \(title.index)"
        if isMain { label += " (main)" }
        if role?.role == .junk { label += " (junk)" }
        label += " — \(timeString(title.duration)), \(title.chapters.count) chapter\(title.chapters.count == 1 ? "" : "s")"
        if title.chapters.isEmpty { label += " — no chapter marks" }
        return label
    }



    /// One saved video, as a card on the shelf.
    ///
    /// Poster on top, what it is underneath — the shape every tube site uses,
    /// for the reason every tube site uses it: you find a video by recognising
    /// it, not by reading a filename. The title it was cut from is a caption
    /// down at the bottom, because once a scene exists the title it came off
    /// is trivia. That is the whole point of this section replacing the list
    /// of titles: the disc is where these came from, and this is what you have.
    private func savedSceneCard(_ scene: SavedScene, of disc: DVDProject,
                                title: HandBrakeTitle,
                                sheet: URL?, allSheets: [URL]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                sceneThumb(scene, of: disc, title: title)
                Text(timeString(scene.group.duration))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
                    .padding(4)
            }
            .overlay(alignment: .topLeading) {
                Text(scene.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    // Black, slightly see-through. Accent blue on every card
                    // made a shelf of scenes read as a row of buttons, and the
                    // label is a name, not an action.
                    .background(scene.isExtra ? Color.orange.opacity(0.85)
                                              : Color.black.opacity(0.62),
                                in: Capsule())
                    .padding(4)
            }
            .overlay(alignment: .topTrailing) {
                // Not ripped yet is a STATE, not an error — the marks are
                // saved, the video just hasn't been cut off the disc.
                if scene.file == nil {
                    Image(systemName: "opticaldisc")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(.black.opacity(0.6), in: Circle())
                        .padding(4)
                        .help("Saved, not ripped yet — it still only exists on the disc")
                }
            }

            HStack(alignment: .center, spacing: 8) {
                performerFace(scene.performer)
                VStack(alignment: .leading, spacing: 2) {
                    // .title3 is 15 pt to .callout's 12 — the who is the line you
                    // read on a shelf, and it was the smallest thing on the card.
                    Text(scene.performer.isEmpty ? scene.baseName : scene.performer)
                        .font(.title3.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 5) {
                        // Format leads. Pinned to the right edge by a Spacer it
                        // read as a separate thing bolted onto the card, when it
                        // is the first fact about the video: how far along it is.
                        Text(scene.format)
                            .fontWeight(.semibold)
                            .foregroundStyle(deliveryColour(scene.delivery))
                            .help(deliveryHelp(scene.delivery))
                        Text("·")
                        Text("Title \(title.index)")
                        Spacer(minLength: 0)
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            thumbnailButton(scene, of: disc, title: title, sheet: sheet, all: allSheets)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
        }
        // The card is a card: its own surface, its own corners, and the poster
        // inset from the edge rather than bleeding to it. Bare stacked
        // rectangles with the captions floating under them read as a rendering
        // fault, not as a layout.
        .padding(6)
        .background(Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .stroke(.quaternary, lineWidth: 0.5))
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        // Anywhere on the card opens the scene — including one that is still
        // only chapter marks. It used to load the Scene Ripper for those,
        // which answers "where does this scene start" with a question about
        // chapter numbers when the disc could just play it.
        .onTapGesture { openScene(scene, of: disc, title: title) }
        .contextMenu {
            Button("Open Scene") { openScene(scene, of: disc, title: title) }
            Button("Edit Chapter Marks") {
                viewModel.previewFile = nil
                viewModel.openChapterPicker(project: disc, title: title)
            }
            Button("Play") {
                if let file = scene.file {
                    viewModel.previewFile = file
                } else {
                    viewModel.playDisc(project: disc, title: title.index,
                                       chapter: scene.group.range.lowerBound)
                }
            }
            Divider()
            Button("Edit Scenes on Title \(title.index)") {
                viewModel.openChapterPicker(project: disc, title: title)
            }
        }
        .help(scene.file?.path ?? "\(scene.baseName) — saved, not ripped yet")
    }

    /// The scene's contact sheet, thumbnail-sized, beside its caption.
    ///
    /// It used to be reachable only by finding it in the Files browser among
    /// everything else Screens/ holds, which is a strange place to keep the
    /// twelve-frame answer to "what is actually in this scene". Here it sits
    /// on the scene it describes. A Button rather than `.onTapGesture` because
    /// the whole card is already tappable and a button reliably wins.
    /// Says what it does instead of being a 54 pt picture you have to guess
    /// is clickable — and says the OTHER thing when there is nothing to view
    /// yet, so a scene with no sheet stops being a card with a gap in it.
    private func thumbnailButton(_ scene: SavedScene, of disc: DVDProject,
                                 title: HandBrakeTitle,
                                 sheet: URL?, all: [URL]) -> some View {
        let building = viewModel.contactSheetProgress[
            ConversionViewModel.sheetKey(title: title.index, group: scene.group)] != nil
        return Button {
            if let sheet {
                viewModel.openLightbox(all, at: sheet)
            } else {
                viewModel.buildContactSheet(project: disc, title: title, group: scene.group)
            }
        } label: {
            Label(sheet != nil ? "View Thumbnails"
                               : (building ? "Generating…" : "Generate Thumbnails"),
                  systemImage: sheet != nil ? "rectangle.grid.3x2" : "wand.and.stars")
                .font(.caption2)
                .frame(maxWidth: .infinity)
        }
        .controlSize(.small)
        .disabled(building || (sheet == nil && disc.source == nil))
        .help(sheet != nil
              ? "\(SceneContactSheet.samples) frames from this scene — ← and → step through the others"
              : "Decode \(SceneContactSheet.samples) frames from the disc for this scene")
    }

    /// Open THIS scene, left of the play button.
    ///
    /// The row already opened on tap, which nobody found — the only thing on
    /// it that looked pressable was Play. A ripped scene opens its own pane
    /// (cast, crop, facts, Send to Encoder); one that is still only a set of
    /// chapter marks has no file to open, so it goes to the Scene Editor on
    /// its own title, which is where its in and out points live.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func editSceneButton(_ scene: SavedScene, of disc: DVDProject,
                                 title: HandBrakeTitle) -> some View {
        Button {
            if let file = scene.file {
                viewModel.openSceneDetails(file, in: disc)
            } else {
                viewModel.previewFile = nil
                viewModel.openChapterPicker(project: disc, title: title)
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.title3)
        }
        .buttonStyle(.borderless)
        .help(scene.file == nil
              ? "Not ripped yet — open the Scene Editor on this title to change its chapter marks"
              : "Open this scene: cast, crop, and send it to the encoder")
    }

    /// The disc's feature title — what "Edit Scenes" opens without asking.
    private var mainTitle: HandBrakeTitle? {
        guard let scan = project.scan ?? project.discs.compactMap(\.scan).first else { return nil }
        return scan.titles.first { $0.index == scan.mainFeature }
            ?? scan.titles.max { $0.duration < $1.duration }
    }

    private func editMainTitleScenes() {
        guard let title = mainTitle else { return }
        viewModel.previewFile = nil
        viewModel.openChapterPicker(project: project, title: title)
    }

    /// Open a scene: the file when one exists, the disc when it doesn't.
    private func openScene(_ scene: SavedScene, of disc: DVDProject, title: HandBrakeTitle) {
        // The disc goes along even when the file exists. Sending nil for a
        // ripped scene is why none of this showed up: `disc` is what draws the
        // Edit Scene button, so the scenes most likely to be clicked — the
        // finished ones — got a pane with nothing new in it.
        let spec = disc.source.map {
            ConversionViewModel.SceneDetailsTarget.DiscScene(
                source: $0.url, titleIndex: title.index,
                chapters: scene.group.range, duration: scene.group.duration)
        }
        guard scene.file != nil || spec != nil else {
            viewModel.openChapterPicker(project: disc, title: title)
            return
        }
        viewModel.openSceneDetails(file: scene.file, disc: spec, in: disc)
    }

    /// The performer's face, left of the two lines it stands beside, sized to
    /// their combined height.
    ///
    /// Only drawn when there IS a headshot. A grey circle on every card whose
    /// performer nobody has a picture of is noise, and it would indent the
    /// name on those cards to line up with a picture that isn't there.
    @ViewBuilder
    private func performerFace(_ name: String) -> some View {
        let who = name.trimmingCharacters(in: .whitespaces)
        let _ = viewModel.headshotsVersion   // re-render when pics land
        if !who.isEmpty,
           let url = PerformerStore.shared.headshotURL(for: who),
           let image = CoverThumbs.thumbnail(for: url, maxPixel: 96) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .libraryBlur(width: 38)
                .frame(width: 38, height: 38)
                .background(.quaternary)
                .clipShape(Circle())
                .help(who)
        }
    }

    private func sceneThumb(_ scene: SavedScene, of disc: DVDProject,
                            title: HandBrakeTitle) -> some View {
        let cached = disc.source.map {
            ChapterThumbnailService.cached(source: $0.url, titleIndex: title.index)
        } ?? [:]
        let chapter = posterChapter(scene.group, in: cached)
        let spans = title.chapters
            .filter { scene.group.range.contains($0.index) }
            .map { SceneCardThumb.DiscFrame.Span(index: $0.index, duration: $0.duration) }
        // The offset-0 thumb shows immediately; the card then decodes the real
        // poster a few seconds in, because chapter one frame one is the fade.
        return SceneCardThumb(
            scene: scene,
            fallback: cached[chapter]?.url,
            disc: disc.source.map {
                SceneCardThumb.DiscFrame(
                    source: $0.url,
                    titleIndex: title.index,
                    chapter: chapter,
                    chapterDuration: title.chapters.first { $0.index == chapter }?.duration ?? 0,
                    chapters: spans)
            },
            project: disc.folderURL)
    }

    /// Play whichever copy exists. The disc is always an option — it is the one
    /// thing that is definitely there — so this never renders as a dead button.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func playSceneMenu(_ scene: SavedScene, of disc: DVDProject) -> some View {
        Menu {
            if let file = scene.file {
                Button("Play \(file.pathExtension.uppercased())") {
                    viewModel.previewDiscTitle = nil
                    viewModel.previewDiscChapter = nil
                    viewModel.previewFile = file
                }
            }
            if disc.source != nil {
                Button("Play ISO from chapter \(scene.group.range.lowerBound)") {
                    viewModel.playDisc(project: disc, title: scene.titleIndex,
                                       chapter: scene.group.range.lowerBound)
                }
            }
            if let file = scene.file {
                Divider()
                Button("Reveal in Finder") {
                    NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: "")
                }
            }
        } label: {
            Label("Play \(scene.format)", systemImage: "play.fill")
                .font(.caption2)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Play this \(scene.unit.lowercased()) — the file if it exists, the disc either way")
    }


    /// The Title Kind, as a tinted pill that is also the control that changes it.
    /// Shows the unified classification in one list.
    private func kindMenu(title: HandBrakeTitle, kind: TitleKind, role: TitleRoleChoice?,
                          of disc: DVDProject) -> some View {
        return Menu {
            ForEach(TitleKind.allCases, id: \.self) { option in
                Button {
                    viewModel.setTitleKind(option, title: title.index, of: disc)
                } label: {
                    Label(option.label, systemImage: option == kind ? "checkmark" : option.symbol)
                }
            }
            if role?.userSet == true {
                Divider()
                Button("Use the app's suggestion") {
                    viewModel.setTitleKind(.scene, title: title.index, of: disc)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: kind.symbol).font(.caption2)
                Text(kind.label).font(.caption)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(kindTint(kind).opacity(0.18), in: Capsule())
            .foregroundStyle(kindTint(kind))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(role?.userSet == true
              ? "\(kind.label) — set by hand"
              : "\(kind.label) — \(role?.reason ?? "suggested"). Click to change.")
    }

    private func kindTint(_ kind: TitleKind) -> Color {
        switch kind {
        case .feature: .blue
        case .scene, .bts, .interview, .trailer, .intro, .outro, .credits, .slideshow, .menu: .green
        case .junk: .secondary
        }
    }

    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func chapterNameHint(_ title: HandBrakeTitle) -> String? {
        let names = title.chapters.compactMap(\.name).filter {
            // "Chapter 7" tells nobody anything.
            !$0.isEmpty && !$0.lowercased().hasPrefix("chapter ")
        }
        guard !names.isEmpty else { return nil }
        return names.prefix(5).joined(separator: " · ") + (names.count > 5 ? " …" : "")
    }


    /// First content VOB (VTS_xx_1+) for direct source preview; menu VOBs
    /// (VTS_xx_0) are skipped. ISO sources can't be previewed without a rip.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func firstContentVOB(of source: DVDSource) -> URL? {
        guard source.kind != .iso else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: source.url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.lastPathComponent.range(of: #"^VTS_\d+_[1-9]\.VOB$"#,
                                                 options: [.regularExpression, .caseInsensitive]) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
    }

    private func timeString(_ seconds: Double) -> String {
        let t = Int(seconds)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: - File tree (Finder-style)

/// One folder level: subfolders nest via disclosure triangles (children load
/// when expanded) — clicking a folder NAME lists its contents in the right
/// panel, Finder-style. Files are clickable rows that preview there too.
/// The DVD case turning on its spine.
///
/// Animatable is the point: SwiftUI hands this modifier every intermediate
/// angle, so the specular band and the shadow can be computed FROM the
/// rotation instead of being separate animations that drift out of step with
/// it. `edgeOn` peaks at 90° — the case is side-on to the viewer, catching the
/// most light and casting the least shadow.
struct CoverFlip: ViewModifier, Animatable {
    var angle: Double
    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        let edgeOn = abs(sin(angle * .pi / 180))
        return content
            .overlay {
                // Light sliding across the artwork: a soft band that tracks
                // the rotation and is brightest as the case turns through
                // side-on. Screen blend so it lifts the art instead of
                // whitewashing it.
                LinearGradient(
                    colors: [.clear, .white.opacity(0.75 * edgeOn), .clear],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                .offset(x: (angle / 180 - 0.5) * 120)
                .blendMode(.screen)
                .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: ProjectDetailView.coverCorner
                                        + ProjectDetailView.coverBorder, style: .continuous))
            .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            // Shadow outside the rotation, so it tracks the silhouette: still
            // tighter as the case turns edge-on and has less of itself to cast
            // one. Much smaller than it was — the artwork is the thing being
            // looked at, and a 20 pt drop under it was reading as chrome.
            .shadow(color: .black.opacity(0.16 - 0.08 * edgeOn),
                    radius: 6 - 4 * edgeOn,
                    x: 0, y: 3 - 2 * edgeOn)
    }
}



/// Opens a folder in Finder. Sits on every folder in the detail pane — the
/// section headers and every folder row inside them.
struct OpenInFinderButton: View {
    let folder: URL
    @State private var hovering = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(folder)
        } label: {
            Image(systemName: "folder")
                .font(.caption)
                .foregroundStyle(hovering ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Open \(folder.lastPathComponent) in Finder")
    }
}

/// A video's preview frame, decoded on demand and kept only in memory.
/// Measured at 0.05–0.7 s per file, so the row simply shows its icon until the
/// frame arrives — no file is written anywhere to make this fast.
struct VideoFrameView: View {
    let video: URL
    let width: CGFloat
    let height: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .libraryBlur(width: width)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay(Image(systemName: "film")
                        .font(.caption2)
                        .foregroundStyle(.tertiary))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: video) {
            if let hit = SceneThumbs.cached(for: video) { image = hit; return }
            image = await SceneThumbs.frame(for: video)
        }
    }
}

struct FileTreeView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let directory: URL

    var body: some View {
        let all = Self.children(of: directory)
        // A video's sibling thumbnail (<stem>.jpg) renders ON its row, not as
        // its own row.
        let videoStems = Set(all.filter { FileRowView.videoExtensions.contains($0.pathExtension.lowercased()) }
            .map { $0.deletingPathExtension().lastPathComponent })
        let items = all.filter { item in
            !(["jpg", "jpeg", "png"].contains(item.pathExtension.lowercased())
                && videoStems.contains(item.deletingPathExtension().lastPathComponent))
        }
        VStack(alignment: .leading, spacing: 2) {
            if items.isEmpty {
                Text("Empty")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(items, id: \.self) { item in
                if (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    DisclosureGroup {
                        FileTreeView(directory: item)
                            .padding(.leading, 10)
                    } label: {
                        HStack(spacing: 6) {
                            Label(item.lastPathComponent, systemImage: "folder")
                                .lineLimit(1)
                                .contentShape(Rectangle())
                                .onTapGesture { viewModel.previewFile = item }
                                .help("Show this folder's contents in the right panel (▸ expands inline)")
                            Spacer(minLength: 4)
                            OpenInFinderButton(folder: item)
                        }
                    }
                } else {
                    FileRowView(url: item)
                }
            }
        }
    }

    /// Visible children, directories first; Synology/Apple sidecars and any
    /// dotfiles (.DS_Store & co) are always hidden.
    /// Listings per directory. Rendering a project asks for these repeatedly —
    /// the subfolder list, each section's tree, the root files, the clutter
    /// count, the encode queue — and every one was a fresh SMB round trip ON
    /// THE MAIN THREAD while the body evaluated. That's the pause between
    /// clicking a project and seeing it. Warmed off-thread before the page
    /// renders; every writer invalidates.
    private static var listings: [URL: [URL]] = [:]
    private static let listingsLock = NSLock()

    static func invalidate(_ directory: URL? = nil) {
        listingsLock.lock(); defer { listingsLock.unlock() }
        if let directory {
            listings = listings.filter { !$0.key.path.hasPrefix(directory.path) }
        } else {
            listings.removeAll()
        }
    }

    static func children(of url: URL) -> [URL] {
        listingsLock.lock()
        if let hit = listings[url] { listingsLock.unlock(); return hit }
        listingsLock.unlock()
        let result = read(url)
        listingsLock.lock()
        listings[url] = result
        listingsLock.unlock()
        return result
    }

    private static func read(_ url: URL) -> [URL] {
        let all = ((try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.lastPathComponent != "@eaDir" && !$0.lastPathComponent.hasPrefix(".") }
        func isDir(_ u: URL) -> Bool {
            (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
        return all.sorted {
            if isDir($0) != isDir($1) { return isDir($0) }
            return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }
}

/// A clickable file row: click → preview in the right panel (replaces the
/// Activity log until closed).
struct FileRowView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let url: URL

    static let videoExtensions: Set<String> = ["mkv", "mp4", "avi", "mpg", "vob", "m4v", "mov", "webm", "wmv"]
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "tif", "tiff"]

    private var isSelected: Bool { viewModel.previewFile == url }

    private var isVideo: Bool { Self.videoExtensions.contains(url.pathExtension.lowercased()) }

    /// A legacy sibling JPG, in folders that still have them. Everything else
    /// decodes its frame on demand into memory (VideoFrameView).
    private var siblingThumb: URL? {
        guard isVideo else { return nil }
        return SceneThumbs.legacySibling(for: url)
    }

    private var fileSize: String? {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var body: some View {
        HStack(spacing: 6) {
            if let thumb = siblingThumb {
                CoverThumbView(url: thumb, width: 56, height: 34)
            } else if isVideo {
                VideoFrameView(video: url, width: 56, height: 34)
            } else {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
            }
            Text(url.lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if let fileSize {
                Text(fileSize)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(isSelected ? Color.accentColor.opacity(0.15) : .clear,
                    in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture { viewModel.previewFile = url }
        .contextMenu {
            if ["jpg", "jpeg", "png"].contains(url.pathExtension.lowercased()) {
                Button("Trim White Border") {
                    viewModel.trimCover(url)
                }
                .help("Crop scanner-bed white off the edges — leaves the image alone if there isn't any")
                Divider()
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
            }
            if Self.videoExtensions.contains(url.pathExtension.lowercased()) {
                Button("Open in Scene Marker Editor") {
                    viewModel.openSceneEditor(url: url)
                }
            }
            Button("Open") { NSWorkspace.shared.open(url) }
        }
        .help(url.lastPathComponent)
    }

    private var icon: String { Self.iconName(for: url) }

    static func iconName(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if Self.videoExtensions.contains(ext) { return "film" }
        if Self.imageExtensions.contains(ext) { return "photo" }
        if ext == "iso" || ext == "img" { return "opticaldisc" }
        if ["md", "txt", "nfo", "log"].contains(ext) { return "doc.text" }
        return "doc"
    }
}

private struct StepTile: View {
    let step: ConversionViewModel.OrganizeStep
    let running: Bool
    let done: Bool
    /// Ran, produced something, but not everything it was supposed to.
    var partial: Bool = false
    var partialNote: String?
    /// 0…1 for the running step.
    let progress: Double
    let action: () -> Void
    @State private var hovering = false
    @State private var pulse = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: partial && !running
                      ? "exclamationmark.triangle.fill" : step.icon)
                    .font(.title3)
                Text(running ? step.title
                     : done ? "\(step.title) ✓"
                     : partial ? "\(step.title) — partial"
                     : step.title)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            // Ink once it's done, grey while it's still to do — the row reads
            // as a checklist filling in. Amber for partial: it has to be
            // distinguishable at a glance from both, or it just reads as done.
            .foregroundStyle(running ? Color.secondary
                             : done ? Color.primary
                             : partial ? Color.orange : Color.secondary)
            .fontWeight(done && !running ? .semibold : .regular)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 9)
                    .fill(hovering ? AnyShapeStyle(Color.primary.opacity(0.12))
                          : AnyShapeStyle(.quaternary.opacity(done && !running ? 0.85 : 0.5)))
                // A real fill, left to right. Detect Scenes and Tidy count
                // their own work; the disc scan and the web searches can't, so
                // those ease toward 90% and only complete when the step does.
                if running {
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 9)
                            .fill(Color.primary.opacity(0.20))
                            .frame(width: geo.size.width * progress)
                            .animation(.easeInOut(duration: 0.35), value: progress)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(partial && !running ? Color.orange.opacity(0.55)
                    : hovering ? Color.primary.opacity(0.45) : .clear, lineWidth: 1))
        .help(partialNote ?? "")
        .scaleEffect(pulse ? 1.06 : 1)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .onChange(of: running) { _, isRunning in
            // The pulse marks the moment it finished — a check that just
            // appears is easy to miss when four tiles are working.
            if !isRunning, done {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.45)) { pulse = true }
                Task {
                    try? await Task.sleep(for: .milliseconds(220))
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { pulse = false }
                }
            }
        }
    }
}

/// One scene as a full-width row: 8 still frames, metadata, and controls.
private struct SceneRowView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let file: URL
    let project: DVDProject
    /// Somebody clicked the heart on this scene.
    let favourite: Bool
    /// Or it credits this favourite performer — derived, never stored, so the
    /// toggle below still means the explicit heart and only that.
    var favouriteVia: String?
    let onEdit: () -> Void

    @State private var stills: [NSImage?] = Array(repeating: nil, count: 8)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 8 stills, horizontally scrollable.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(0..<8, id: \.self) { index in
                        Group {
                            if let image = stills[index] {
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .libraryBlur(width: 56)
                            } else {
                                Rectangle()
                                    .fill(.quaternary)
                                    .overlay(Image(systemName: "film").foregroundStyle(.tertiary))
                            }
                        }
                        .frame(width: 56, height: 42)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        // On the icon, not just on the button, and for BOTH
                        // ways a scene is a favourite. The disc on which every
                        // scene stars somebody you starred should look like it.
                        .overlay(alignment: .topLeading) {
                            if index == 0, favourite || favouriteVia != nil {
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 8))
                                    .foregroundStyle(.pink)
                                    .padding(3)
                                    .background(.black.opacity(0.45), in: Circle())
                                    .padding(2)
                            }
                        }
                        .onTapGesture {
                            let urls = SceneStills.frames(for: file)
                            guard index < urls.count else { return }
                            viewModel.openLightbox(urls, at: urls[index])
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            // Metadata: title, performer, number, runtime, size.
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.title + (project.year.map { " (\($0))" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    let displayName = file.deletingPathExtension().lastPathComponent
                    Text(displayName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(2)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 8) {
                        Button { onEdit() } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .controlSize(.small)
                        Button { viewModel.previewFile = file } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        .controlSize(.small)
                        Button {
                            var record = SceneStore.record(project: project.folderURL, file: file)
                            record.favourite = !record.favourite
                            viewModel.saveScene(record, project: project.folderURL)
                        } label: {
                            Image(systemName: favourite ? "heart.fill" : "heart")
                                .font(.caption)
                                .foregroundStyle(favourite ? .pink : .secondary)
                        }
                        .buttonStyle(.plain)
                        // Deliberately still reflects the EXPLICIT heart only.
                        // Filling it for a derived favourite would offer a
                        // "remove" that removes nothing — the way back is to
                        // unstar the performer.
                        .help(favourite ? "Remove from favourites"
                              : favouriteVia.map { "Already a favourite — stars \($0). Click to heart it in its own right." }
                                ?? "Mark as favourite")
                    }
                    if let size = fileSizeString(file) {
                        Text(size)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
        .task(id: file) {
            let frames = SceneStills.loadedFrames(for: file)
            if frames.contains(where: { $0 == nil }) {
                // Not all cached; generate them.
                await SceneStills.generate(for: file)
                stills = SceneStills.loadedFrames(for: file)
            } else {
                stills = frames
            }
        }
    }

    private func fileSizeString(_ url: URL) -> String? {
        // From the project snapshot when there is one. This is asked once per
        // scene row per render, and a stat on the NAS is ~5 ms.
        guard let size = ProjectSnapshot.size(url) else { return nil }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(size))
    }
}

/// Grid of images from a folder, with drill-in support for subfolders.
private struct ImageGridView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let directory: URL
    @State private var expanded: URL?

    /// One height for every thumbnail, so a row of them lines up whatever
    /// shapes are in it.
    static let thumbHeight: CGFloat = 80

    /// Natural width at that height, bounded at both ends: never wider than
    /// 16:9, because one panorama should not take the row, and never narrower
    /// than 24, because this library's contact sheets are 1024 × 6214 and a
    /// true-to-shape sliver of them is 13 pt — too thin to aim at.
    static func thumbWidth(for image: NSImage) -> CGFloat {
        guard image.size.height > 0 else { return thumbHeight }
        let ratio = image.size.width / image.size.height
        return min(thumbHeight * 16 / 9, max(24, thumbHeight * ratio))
    }

    private var isSubfolder: Bool { expanded != nil }

    var body: some View {
        let current = expanded ?? directory
        let children = FileTreeView.children(of: current)
        let images = children.filter { !["json"].contains($0.pathExtension.lowercased()) }
        let folders = images.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        let files = images.filter { !folders.contains($0) }

        VStack(alignment: .leading, spacing: 12) {
            if isSubfolder {
                Button(action: { expanded = nil }) {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.link)
            }

            if folders.isEmpty && files.isEmpty {
                Text("Empty")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // Every thumbnail is 80 pt TALL and as wide as its own shape
                // makes it, packed left to right. It was a four-column grid of
                // equal cells filled edge to edge, which gave a 1024 × 6214
                // contact sheet a quarter of the pane and then cropped it to a
                // letterbox — the two worst things at once: hogging the width
                // AND throwing the picture away. Nothing crops now.
                FlowRow(spacing: 8) {
                    ForEach(folders, id: \.self) { folder in
                        Button(action: { expanded = folder }) {
                            VStack(spacing: 4) {
                                Image(systemName: "folder.fill")
                                    .font(.title2)
                                    .foregroundStyle(.blue)
                                Text(folder.lastPathComponent)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .frame(width: 110, height: Self.thumbHeight)
                            .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(files, id: \.self) { file in
                        if let thumb = CoverThumbs.thumbnail(for: file, maxPixel: 240) {
                            Button(action: { viewModel.openLightbox(files, at: file) }) {
                                Image(nsImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .libraryBlur(width: 150)
                                    .frame(width: Self.thumbWidth(for: thumb),
                                           height: Self.thumbHeight)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .help(file.lastPathComponent)
                        }
                    }
                }
            }
        }
    }
}

/// Wrapping row of pills. The header's left column is narrow now, so a
/// plain HStack of tags would clip; this lays them out line by line.
/// ponytail: SwiftUI has no wrapping stack on macOS 14, and this is 30
/// lines — a package would be sillier.
/// A scene card's picture, and the four pixels along its bottom edge that
/// scrub it.
///
/// The Scene Ripper has had this for chapters since the beginning — the thing
/// you actually want from a thumbnail is not the one frame somebody chose, it
/// is any frame. What the ripper's chips carry as well (±1 s arrows, a play
/// button) belongs to marking BOUNDARIES, which is not a job this page has, so
/// the shelf takes the timeline and leaves the rest.
///
/// Only scenes that have been cut can scrub: the strip seeks a file. One still
/// on the disc keeps its chapter-cache poster, which is the honest picture of
/// a scene that does not exist yet.
private struct SceneCardThumb: View {
    /// Everything a not-yet-ripped scene needs to decode its own poster off
    /// the disc. A struct rather than a closure: the card outlives the row
    /// that built it, and a closure would hold the whole enclosing view alive
    /// with it.
    struct DiscFrame: Equatable {
        let source: URL
        let titleIndex: Int
        /// Which chapter the opening poster comes from.
        let chapter: Int
        let chapterDuration: Double
        /// Every chapter in the scene, in order. A scene spans several, and
        /// each frame is decoded from its own chapter's cell offset — so the
        /// scrubber has to turn "42 seconds into the scene" into "8 seconds
        /// into chapter 18" before it can ask for anything.
        let chapters: [Span]

        struct Span: Equatable {
            let index: Int
            let duration: Double
        }
    }

    let scene: SavedScene
    /// The chapter-cache frame, used until a file exists to seek.
    let fallback: URL?
    /// Nil once the scene has been cut — then the poster comes from the file.
    var disc: DiscFrame?
    /// Where a picked cover is written. The project folder, not a cache.
    var project: URL

    @State private var frame: URL?
    /// The picked cover, if this scene has one. It beats every derived frame.
    @State private var cover: URL?
    @State private var scrubbing = false
    /// Pointer is at the bottom edge — the scrubber arms itself.
    @State private var hovering = false
    /// The second currently being decoded, so a drag across 200 px does not
    /// queue 200 ffmpeg runs for frames nobody will see.
    @State private var inFlight: Int?

    private var duration: Double { max(scene.group.duration, 1) }

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { picture }
            // A scene that only exists on the disc is exactly the one you need
            // to look into — it has no file to open and no other way to see
            // what is in it. It used to be the one with no scrubber.
            .overlay(alignment: .bottom) { strip }
            .overlay(alignment: .bottomLeading) { coverButton }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .task(id: scene.file) { await loadPoster() }
    }

    /// Pin whatever is on screen as this scene's cover.
    ///
    /// Bottom-left: the duration chip has bottom-right and the not-ripped
    /// badge has top-right, and a control that moves depending on which
    /// badges a card happens to have is a control you hunt for.
    @ViewBuilder
    private var coverButton: some View {
        let showingCover = cover != nil && frame == cover
        Button {
            if showingCover {
                SceneCoverStore.clear(project: project, sceneID: scene.id)
                cover = nil
                Task { await loadPoster() }
            } else if let frame,
                      let saved = SceneCoverStore.set(frame, project: project, sceneID: scene.id) {
                // Show the STORED copy, so what is on screen is the file that
                // will still be there after the frame cache is wiped.
                cover = saved
                self.frame = saved
            }
        } label: {
            Image(systemName: showingCover ? "rectangle.badge.checkmark" : "rectangle.badge.plus")
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(4)
                .background(showingCover ? Color.accentColor.opacity(0.9) : .black.opacity(0.6),
                            in: Circle())
        }
        .buttonStyle(.plain)
        .padding(4)
        .disabled(frame == nil)
        .help(showingCover
              ? "This frame is the scene's cover — click to go back to the automatic one"
              : "Use this frame as the scene's cover")
    }

    @ViewBuilder
    private var picture: some View {
        if let frame = frame ?? fallback, let image = NSImage(contentsOf: frame) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .libraryBlur(width: 200)
        } else {
            Rectangle()
                .fill(.quaternary)
                .overlay(Image(systemName: "film").font(.title3).foregroundStyle(.tertiary))
        }
    }

    /// Thin until you go for it, then thick enough to actually hit.
    ///
    /// A 4 pt line with a 10 pt target loses the race against the card's own
    /// tap: miss by three pixels and the scene OPENS instead of scrubbing,
    /// which is a modal detour away from what you were doing. So the target
    /// grows to 26 pt the moment the pointer is anywhere near the bottom edge,
    /// and the bar itself thickens to 18 so it is obvious which of the two
    /// things a click is about to do.
    ///
    /// Resting height stays small on purpose. The picture is the content; a
    /// permanent 26 pt bar across every card is a control competing with the
    /// thing it describes.
    private var strip: some View {
        let active = hovering || scrubbing
        return GeometryReader { geometry in
            Rectangle()
                .fill(scrubbing ? Color.accentColor.opacity(0.9)
                                : Color.white.opacity(hovering ? 0.55 : 0.25))
                .frame(height: active ? 18 : 4)
                .frame(maxHeight: .infinity, alignment: .bottom)
                // On the FILLED frame, so the hit area is the whole zone below
                // rather than just the drawn bar — the growth has to apply to
                // what you can click, not only to what you can see.
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            scrubbing = true
                            // A file decodes locally, so tracking the drag is
                            // free. A disc frame is an SMB read and an ffmpeg
                            // run per second dragged over — that one waits for
                            // the finger to stop. A tap ends immediately, so
                            // "click the line" behaves the same either way.
                            guard scene.file != nil else { return }
                            seek(to: second(at: value.location.x, width: geometry.size.width))
                        }
                        .onEnded { value in
                            scrubbing = false
                            guard scene.file == nil else { return }
                            seek(to: second(at: value.location.x, width: geometry.size.width))
                        }
                )
        }
        .frame(height: active ? 26 : 14)
        // The zone that ARMS it is the resting 14 pt, so approaching the edge
        // is what triggers the growth — and once grown, the pointer is well
        // inside the taller zone, so it cannot flicker back off.
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: active)
    }

    private func second(at x: CGFloat, width: CGFloat) -> Int {
        Int(min(1, max(0, x / max(width, 1))) * duration)
    }

    private func loadPoster() async {
        // A picked cover beats everything derived — that is the whole point of
        // picking one.
        cover = SceneCoverStore.cover(project: project, sceneID: scene.id)
        if let cover {
            frame = cover
            return
        }
        guard let file = scene.file else {
            // Nothing cut yet, so the poster comes off the disc. `fallback` is
            // the chapter's own first frame — the fade-in — which is why it is
            // only what shows while the real one decodes.
            guard let disc else { frame = nil; return }
            frame = ChapterThumbnailService.cachedPoster(source: disc.source,
                                                         titleIndex: disc.titleIndex,
                                                         chapter: disc.chapter) ?? fallback
            if let made = try? await ChapterThumbnailService().posterFrame(
                source: disc.source, titleIndex: disc.titleIndex,
                chapter: disc.chapter, chapterDuration: disc.chapterDuration) {
                frame = made
            }
            return
        }
        frame = SceneFrameService.cached(file, at: SceneFrameService.posterSecond) ?? fallback
        if let made = await SceneFrameService.frame(file, at: SceneFrameService.posterSecond) {
            frame = made
        }
    }

    private func seek(to second: Int) {
        guard inFlight != second else { return }
        guard let file = scene.file else { seekDisc(to: second); return }
        if let hit = SceneFrameService.cached(file, at: second) { frame = hit; return }
        inFlight = second
        Task {
            let made = await SceneFrameService.frame(file, at: second)
            // Only paint it if the drag hasn't moved on — otherwise a slow
            // decode lands after a faster one and the picture jumps backwards.
            if inFlight == second, let made { frame = made }
            if inFlight == second { inFlight = nil }
        }
    }

    /// The same seek, off the disc: `second` is into the SCENE, and every
    /// frame is decoded relative to a chapter's own cell, so it has to be
    /// walked down into a chapter first.
    private func seekDisc(to second: Int) {
        guard let disc, !disc.chapters.isEmpty else { return }
        var remaining = Double(second)
        var target = disc.chapters[0]
        for span in disc.chapters {
            target = span
            if remaining < span.duration { break }
            remaining -= span.duration
        }
        // Past the end of the last chapter, sit at its end rather than asking
        // for an offset that isn't in the cell.
        let offset = Int(min(remaining, max(target.duration - 1, 0)))
        inFlight = second
        Task {
            let made = try? await ChapterThumbnailService().scrubFrame(
                source: disc.source, titleIndex: disc.titleIndex,
                chapter: target.index, offsetSeconds: offset,
                chapterDuration: target.duration)
            if inFlight == second, let made { frame = made.url }
            if inFlight == second { inFlight = nil }
        }
    }
}

struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                y += lineHeight + spacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(widest, maxWidth), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += lineHeight + spacing
                x = bounds.minX
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}


/// The DVD page's shape while its folder reads are still in flight: poster,
/// title, pills, facts, buttons — all as grey blocks with a highlight sweeping
/// across them. Nothing here touches the disk, which is the entire point.
struct ProjectSkeleton: View {
    @State private var sweep: CGFloat = -1

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 14) {
                    block(width: 240, height: 340)
                    VStack(alignment: .leading, spacing: 10) {
                        block(width: 260, height: 28)          // title
                        HStack(spacing: 6) {                   // pills
                            block(width: 54, height: 18, radius: 9)
                            block(width: 62, height: 18, radius: 9)
                            block(width: 80, height: 18, radius: 9)
                        }
                        ForEach(0..<4, id: \.self) { _ in
                            HStack(spacing: 10) {
                                block(width: 62, height: 13)
                                block(width: 150, height: 13)
                            }
                        }
                        Spacer(minLength: 0)
                        block(height: 44, radius: 9)           // organize
                        HStack(spacing: 6) {                   // the four tiles
                            ForEach(0..<4, id: \.self) { _ in block(height: 58, radius: 9) }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        block(width: 120, height: 22)          // section heading
                        block(height: 64, radius: 9)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: false)) {
                sweep = 2
            }
        }
    }

    /// One grey block with the highlight passing through it. The sweep is
    /// attached to this view's own value — a repeatForever inside a global
    /// withAnimation would drag every other layout change into its curve.
    private func block(width: CGFloat? = nil, height: CGFloat, radius: CGFloat = 6) -> some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(.quaternary)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .overlay {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .primary.opacity(0.10), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.6)
                        .offset(x: sweep * geo.size.width)
                        .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: false),
                                   value: sweep)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius))
    }
}
