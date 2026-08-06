import SwiftUI
import ImageIO

// Sidebar: the library's DVD projects plus the conversion job queue.
// Selection drives the detail pane via ConversionViewModel.sidebarSelection.
// Projects can render as a list (thumbnail rows) or a cover grid, and filter
// by organized/unorganized layout.
struct ProjectBrowserView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @AppStorage("libraryViewGrid") private var gridMode = false
    /// Deliberately NOT @AppStorage: the filter resets to All on every launch.
    ///
    /// It used to persist, and that cost a genuinely bad afternoon. Left on
    /// "Organized" weeks ago, the library came back every launch showing a
    /// subset with no indication it was filtered — which reads exactly like
    /// the app failing to see folders that are plainly there in Finder. A
    /// sort order surviving a relaunch is a preference; a filter surviving one
    /// is a lie about what you own.
    @State private var filterRaw = LibraryFilter.all.rawValue
    @AppStorage("librarySort") private var sortRaw = LibrarySort.name.rawValue
    @AppStorage("groupCollections") private var groupCollections = true
    /// Search text lives on the ViewModel — the detail page's tag pills set
    /// it too ("click a tag to filter the library").
    private var searchText: String { viewModel.librarySearch }
    /// Drilled-into collection (grouped mode). nil = top level.
    @State private var activeCollection: String?
    /// DVDs or the favourites list. View state, not a setting — you flip it,
    /// look at something, and flip back.
    @State private var mode: SidebarMode = .dvds
    /// Rename-folder alert target + edited name.
    @State private var renameTarget: DVDProject?
    @State private var renameText = ""

    private var filter: LibraryFilter { LibraryFilter(rawValue: filterRaw) ?? .all }
    private var sort: LibrarySort { LibrarySort(rawValue: sortRaw) ?? .name }

    /// What the list is showing. The icon FILLS when a filter is on, so a
    /// narrowed library can never look like the whole one again.
    private var filterMenu: some View {
        Menu {
            Picker("Show", selection: $filterRaw) {
                Text("All").tag(LibraryFilter.all.rawValue)
                Text("Organized").tag(LibraryFilter.organized.rawValue)
                Text("To Do").tag(LibraryFilter.unorganized.rawValue)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: filter == .all
                  ? "line.3.horizontal.decrease.circle"
                  : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(filter == .all ? Color.secondary : Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(filter == .all
              ? "Showing everything. Filter by organize-dvd folder layout."
              : "Filtered to \(filter == .organized ? "Organized" : "To Do") — most of the library is hidden")
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $sortRaw) {
                ForEach(LibrarySort.allCases, id: \.rawValue) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Cover Grid", isOn: $gridMode)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort by name or folder dates, and switch between list and cover grid")
    }

    /// Shared with the DVD picker — one definition of what a filter matches.
    private var filteredProjects: [DVDProject] {
        viewModel.libraryProjects(filter: filter, sort: sort)
    }

    /// Grouped mode scopes the list: top level shows standalone titles (plus
    /// collection entries); inside a collection, only its members. Searching
    /// always flattens across everything.
    private var isGrouping: Bool { groupCollections && searchText.isEmpty }

    /// What library you are looking at, and the way back to it in Finder.
    ///
    /// The rescan button used to live at the BOTTOM of the sidebar, under the
    /// project count, where nobody found it — the same way the collection rows
    /// hid 62 titles behind one row and read as "my DVDs are missing". A
    /// control you have to already know about is not a control.
    private var libraryHeader: some View {
        let roots = AppSettings.shared.libraryRoots
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("DVD Collection")
                    .font(.headline)
                Button {
                    // Reveal rather than open: the library root's PARENT is
                    // where you go to add one, and revealing shows both.
                    if let root = roots.first {
                        NSWorkspace.shared.selectFile(root.path, inFileViewerRootedAtPath: "")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.caption2)
                        Text(roots.count > 1
                             ? "\(roots.count) libraries"
                             : "/\(roots.first?.lastPathComponent ?? "no library")/")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(roots.isEmpty)
                .help(roots.first.map { "Show \($0.path) in Finder" } ?? "No library yet")
            }
            Spacer(minLength: 4)
            if viewModel.isLoadingLibrary {
                ProgressView().controlSize(.small).scaleEffect(0.7)
                    .frame(width: 20, height: 20)
            }
            // One menu instead of a naked refresh arrow. Reveal-in-Finder was
            // hidden behind the path line and rescan behind an icon that could
            // as easily have meant "undo" — both are occasional, deliberate
            // things, which is what a menu is for.
            Menu {
                Button("Open in Finder") {
                    if let root = roots.first {
                        NSWorkspace.shared.selectFile(root.path, inFileViewerRootedAtPath: "")
                    }
                }
                .disabled(roots.isEmpty)
                Button("Rescan Collection") {
                    viewModel.loadLibrary(forceRescan: true)
                }
                .disabled(viewModel.isLoadingLibrary)
                Divider()
                Button("Favourite Scenes…") { viewModel.showingFavoriteScenes = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 20)
            .help("Open the library in Finder, rescan it, or browse favourites")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// DVDs or performers. Two lists of the same library, and the toggle says
    /// which one you are reading — the search box below it means different
    /// things in each, so it belongs directly above the results and below the
    /// search that filters them.
    enum SidebarMode: String, CaseIterable, Identifiable {
        case dvds, performers
        var id: String { rawValue }
        var label: String { self == .dvds ? "DVDs" : "Performers" }
    }

    private var modeToggle: some View {
        Picker("", selection: $mode) {
            ForEach(SidebarMode.allCases) { option in
                Text(option.label).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
    }

    /// The favourites list, searchable, as a sidebar of its own.
    ///
    /// Only favourites: the performer database holds every name ever credited
    /// (thousands), and a list you cannot get to the bottom of is not a list
    /// you browse. Clicking one searches the library for them, which is the
    /// only thing you ever want to do from here.
    private var performerList: some View {
        let term = viewModel.librarySearch.trimmingCharacters(in: .whitespaces).lowercased()
        let names = PerformerStore.shared.all
            .filter(\.preferred)
            .map(\.name)
            .filter { term.isEmpty || $0.lowercased().contains(term) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return Group {
            if names.isEmpty {
                Text(term.isEmpty
                     ? "No favourites yet — right-click a name in a film's cast."
                     : "No favourite matches “\(viewModel.librarySearch)”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            } else {
                ForEach(names, id: \.self) { name in
                    HStack(spacing: 7) {
                        Group {
                            if let url = PerformerStore.shared.headshotURL(for: name),
                               let image = CoverThumbs.thumbnail(for: url, maxPixel: 64) {
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .libraryBlur(width: 26)
                            } else {
                                Image(systemName: "person.fill")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .frame(width: 26, height: 26)
                        .background(.quaternary)
                        .clipShape(Circle())
                        Text(name).font(.callout).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // Switch back to the films, filtered to them: the
                        // answer to "who is this" is which discs they are on.
                        mode = .dvds
                        viewModel.librarySearch = name
                    }
                    .contextMenu {
                        Button("Remove from Favorites") {
                            PerformerStore.shared.setFavorite(name, false)
                            viewModel.headshotsVersion &+= 1
                        }
                    }
                }
            }
        }
    }

    private var scopedProjects: [DVDProject] {
        guard isGrouping else { return filteredProjects }
        if let active = activeCollection {
            return filteredProjects.filter { $0.collection == active }
        }
        return filteredProjects.filter { $0.collection == nil }
    }

    private var collectionNames: [String] {
        Array(Set(filteredProjects.compactMap(\.collection)))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func collectionCount(_ name: String) -> Int {
        filteredProjects.filter { $0.collection == name }.count
    }

    private func collectionCover(_ name: String) -> URL? {
        filteredProjects.first { $0.collection == name && $0.coverFront != nil }?.coverFront
    }

    var body: some View {
        @Bindable var vm = viewModel

        List(selection: $vm.sidebarMultiSelection) {
            Section {
                if mode == .performers {
                    performerList
                } else {
                if viewModel.projects.isEmpty && !viewModel.isLoadingLibrary {
                    Button {
                        viewModel.chooseLibraryRoot()
                    } label: {
                        Label("Choose Library Folder…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.link)
                }
                if isGrouping && activeCollection == nil {
                    // Collections drill in; standalone titles follow below.
                    ForEach(collectionNames, id: \.self) { name in
                        CollectionRowView(name: name,
                                          count: collectionCount(name),
                                          cover: collectionCover(name))
                            .contentShape(Rectangle())
                            .onTapGesture { activeCollection = name }
                    }
                }
                if gridMode {
                    coverGrid
                } else {
                    ForEach(scopedProjects) { project in
                        ProjectRowView(project: project)
                            .tag(SidebarItem.project(project.id))
                            .contextMenu { projectMenu(project) }
                    }
                }
                }
            } header: {
                if mode == .performers {
                    HStack(spacing: 8) {
                        Text("Favourite Performers").font(.headline).textCase(nil)
                        Spacer(minLength: 4)
                    }
                    .padding(.vertical, 4)
                } else if let active = activeCollection {
                    HStack(spacing: 6) {
                        Button {
                            activeCollection = nil
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .buttonStyle(.borderless)
                        .help("Back to the full library")
                        Text(active)
                    }
                } else {
                    // The section header earns its row: the title readable,
                    // and the two controls that decide WHAT this list is
                    // showing sitting on it. The filter especially — it used
                    // to be a segmented bar in a strip of its own, which spent
                    // a row restating three words you rarely change.
                    HStack(spacing: 8) {
                        Text("Library")
                            .font(.headline)
                            .textCase(nil)
                        Spacer(minLength: 4)
                        filterMenu
                        sortMenu
                    }
                    .padding(.vertical, 4)
                }
            }

            // Jobs moved to the floating Jobs panel, which is where the same
            // list already appeared while work was running. Two copies of one
            // queue is two things to keep agreeing, and the sidebar's copy
            // pushed the library down the page to show it.
        }
        .listStyle(.sidebar)
        .alert("Rename Folder", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("Folder name", text: $renameText)
            Button("Rename") {
                if let target = renameTarget {
                    viewModel.renameProject(target, to: renameText)
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        } message: {
            Text("The folder name drives everything — title, metadata search, organize — so fixing a typo here fixes them all.")
        }
        .overlay {
            if viewModel.isLoadingLibrary && viewModel.projects.isEmpty {
                // Almost always a cache load (one directory listing per
                // library) — "scanning" made it sound like a NAS walk.
                ProgressView("Loading library…")
            }
        }
        .safeAreaInset(edge: .top) {
            VStack(spacing: 6) {
                libraryHeader
                // A real TextField, not .searchable: the search bar has to
                // work in BOTH places this view is used — the split-view
                // sidebar and the floating library panel — and
                // .searchable(placement: .sidebar) renders nothing outside a
                // NavigationSplitView column, which left the floating panel
                // with no search box at all.
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Title, performer, 60fps, interlaced…", text: $vm.librarySearch)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !viewModel.librarySearch.isEmpty {
                        Button {
                            viewModel.librarySearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear the search")
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                modeToggle
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Text("\(scopedProjects.count)\(filter == .all && !isGrouping ? " of \(viewModel.projects.count)" : "") projects")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Section("Libraries") {
                        ForEach(AppSettings.shared.libraryRoots, id: \.self) { root in
                            Button("Remove “\(root.lastPathComponent)”") {
                                viewModel.removeLibraryRoot(root)
                            }
                        }
                    }
                    Divider()
                    Button("Add Library…") {
                        viewModel.chooseLibraryRoot()
                    }
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Add or remove library folders")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }

    // MARK: - Cover grid

    private var coverGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 10) {
            ForEach(scopedProjects) { project in
                ProjectGridCell(project: project,
                                isSelected: viewModel.sidebarSelection == .project(project.id))
                    .onTapGesture { viewModel.sidebarSelection = .project(project.id) }
                    .contextMenu { projectMenu(project) }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    /// Right-clicking a row inside a multi-selection acts on the whole
    /// selection; right-clicking outside one acts on the row you clicked.
    /// That is the Finder rule, and it is the one people already have.
    private func targets(_ clicked: DVDProject) -> [DVDProject] {
        let selected = viewModel.selectedProjects()
        return selected.count > 1 && selected.contains(where: { $0.id == clicked.id })
            ? selected
            : [clicked]
    }

    @ViewBuilder
    private func projectMenu(_ project: DVDProject) -> some View {
        let batch = targets(project)
        let many = batch.count > 1

        Button("Reveal in Finder") {
            NSWorkspace.shared.selectFile(project.folderURL.path,
                                          inFileViewerRootedAtPath: "")
        }
        Button("Rename Folder…") {
            renameText = project.folderURL.lastPathComponent
            renameTarget = project
        }
        .disabled(many)
        Button(many ? "Rescan \(batch.count) Folders" : "Rescan Folder") {
            for p in batch { viewModel.refreshProject(p) }
        }
        Divider()
        // runFullOrganize, not organizeFolder: the queued pipeline is the one
        // that becomes an Activity with steps, so a batch of 300 is something
        // the Activity window can answer questions about. The old one-shot
        // call reports nothing but log lines.
        Button(many ? "Organize \(batch.count) DVDs" : "Organize DVD") {
            for p in batch { viewModel.runFullOrganize(p) }
        }
        .help(many
              ? "Queue all \(batch.count). Discs are read one at a time; watch progress in Activity (⌘L)."
              : "Tidy, scan, find metadata and detect scenes. Progress in Activity (⌘L).")
        // The metadata step on its own. Organize does it as part of four
        // things, and the other three are pointless on a disc that only ever
        // needed its title looking up — which is most of the ones you come
        // back to. One project opens the browser; a selection queues them and
        // opens each in turn.
        Button(many ? "Find Metadata for \(batch.count)" : "Find Metadata") {
            viewModel.findMetadataForAll(batch)
        }
        .help(many
              ? "Run the metadata step on all \(batch.count), one after another."
              : "Search the metadata sites for this title and import what matches.")
    }
}

enum LibraryFilter: String {
    case all, organized, unorganized
}

enum LibrarySort: String, CaseIterable {
    case name, dateAdded, dateModified

    var label: String {
        switch self {
        case .name: "Name"
        case .dateAdded: "Date Added"
        case .dateModified: "Date Modified"
        }
    }
}

// MARK: - Cover thumbnails

/// Downsampled cover thumbnails, cached — decoding full-size covers over SMB
/// per row is too heavy for a 176-project list.
enum CoverThumbs {
    /// Keyed by URL **and size**. It was keyed by URL alone, so whichever size
    /// was asked for FIRST won for the rest of the session: a picture drawn at
    /// 200 pt in a grid and then opened full-screen handed the lightbox back
    /// the 200 pt copy. That is most of what "the app limits the quality"
    /// looked like — a cap of 1400 was the smaller half of the problem.
    static let cache = NSCache<NSString, NSImage>()

    private static func key(_ url: URL, _ maxPixel: CGFloat) -> NSString {
        "\(url.path)@\(Int(maxPixel))" as NSString
    }

    /// Forget these paths. Cover art is REPLACED IN PLACE — a metadata
    /// re-import overwrites cover-front.jpg at the same URL — so without
    /// this the pane happily shows the old picture forever while the new
    /// one sits on disk.
    ///
    /// Drops everything rather than tracking which sizes were issued per URL.
    /// Invalidation happens on a re-import, i.e. rarely, and the cost is
    /// re-decoding whatever is on screen.
    static func invalidate(_ urls: [URL]) {
        cache.removeAllObjects()
        CoverVersion.shared.value += 1
    }

    static func thumbnail(for url: URL, maxPixel: CGFloat = 240) -> NSImage? {
        let key = key(url, maxPixel)
        if let hit = cache.object(forKey: key) { return hit }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: key)
        return image
    }

    /// Every pixel the file has, with no thumbnailing at all.
    ///
    /// For the lightbox, where downsampling is the bug rather than the
    /// optimisation. This library's contact sheets are 1024 × 6214; capping
    /// the longest side at 1400 renders them 231 px wide, which turns every
    /// caption on them into grey mush. Cached separately and by URL, because
    /// there is only ever one full size.
    static let fullCache = NSCache<NSURL, NSImage>()

    /// Already decoded? Lets a view ask without paying for the decode, so the
    /// blocking version never has to be called from a SwiftUI body.
    static func fullCached(_ url: URL) -> NSImage? {
        fullCache.object(forKey: url as NSURL)
    }

    static func full(for url: URL) -> NSImage? {
        if let hit = fullCache.object(forKey: url as NSURL) { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        fullCache.setObject(image, forKey: url as NSURL)
        return image
    }
}

struct CoverThumbView: View {
    let url: URL?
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
                    .overlay(HeartDiscView().padding(width > 60 ? 12 : 4))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        // The id carries the version stamp: a replaced cover keeps its URL,
        // so keying on the URL alone would never reload it.
        .task(id: "\(url?.absoluteString ?? "")#\(CoverVersion.shared.value)") {
            guard let url else { image = nil; return }
            image = await Task.detached(priority: .utility) {
                CoverThumbs.thumbnail(for: url)
            }.value
        }
    }
}

/// Bumped whenever cover art is rewritten in place, so views keyed on a URL
/// know to re-read it.
@Observable
final class CoverVersion {
    @MainActor static let shared = CoverVersion()
    var value = 0
}

// MARK: - Rows & cells

/// A collection entry at the top level of the grouped library: gold pill
/// look, member count, drill-in chevron.
struct CollectionRowView: View {
    let name: String
    let count: Int
    let cover: URL?

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(ProjectRowView.gold.opacity(0.15))
                    .frame(width: 30, height: 42)
                Image(systemName: "square.stack")
                    .foregroundStyle(ProjectRowView.gold)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(count) title\(count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .help("Open the \(name) collection")
    }
}

struct ProjectRowView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let project: DVDProject
    /// Collection badge color.
    static let gold = Color(red: 0.72, green: 0.55, blue: 0.09)

    var body: some View {
        HStack(spacing: 8) {
            CoverThumbView(url: project.coverFront, width: 30, height: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.title)
                    .lineLimit(1)
                // The year, not the cast. A 30 pt-tall row fits two or three
                // names out of twelve, which tells you nothing and reads as a
                // list that has been cut off — while the year is the one fact
                // that distinguishes two discs with the same title. Same
                // treatment as a collection's title count, because it is the
                // same kind of line: one small grey fact under a name.
                if let year = project.year {
                    Text(String(year))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let collection = project.collection {
                    Text(collection)
                        .font(.caption2)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Self.gold.opacity(0.18), in: Capsule())
                        .foregroundStyle(Self.gold)
                }
            }
            Spacer()
            // What's happening to THIS project — the work outlives the page,
            // so the list has to say where it got to.
            if viewModel.organizePipelineRunning.contains(project.folderURL) {
                ProgressView()
                    .controlSize(.small)
                    .help(viewModel.organizeStatus[project.folderURL] ?? "Organizing…")
            } else if let place = viewModel.organizeQueuePosition(project.folderURL) {
                Text("#\(place)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("Queued for organizing — discs are read one at a time")
            } else if viewModel.jobs.contains(where: {
                $0.sourceURL.path.hasPrefix(project.folderURL.path) && $0.status == .running
            }) {
                Image(systemName: "record.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .help("Ripping")
            }
            // A lookup that needs a person — findable without opening every
            // project to see which one stalled.
            if let issue = viewModel.metadataIssues[project.folderURL] {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help(issue)
            }
            if !project.isOrganized {
                Circle()
                    .fill(.orange)
                    .frame(width: 6, height: 6)
                    .help("Not organized yet — no Source/Scenes/Screens layout")
            }
            Text(project.sourceBadge)
                .font(.caption2)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(badgeColor.opacity(0.2), in: Capsule())
                .foregroundStyle(badgeColor)
        }
        .help(project.displayName)
    }

    private var badgeColor: Color {
        guard let source = project.source else {
            return project.sceneFiles.isEmpty && project.discs.isEmpty ? .secondary : .green
        }
        switch source.kind {
        case .iso: return .blue
        case .videoTSFolder, .looseVideoTS: return .purple
        }
    }
}

private struct ProjectGridCell: View {
    let project: DVDProject
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 4) {
            CoverThumbView(url: project.coverFront, width: 96, height: 134)
                .overlay(alignment: .topTrailing) {
                    if !project.isOrganized {
                        Circle()
                            .fill(.orange)
                            .frame(width: 8, height: 8)
                            .padding(4)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if project.collection != nil {
                        Circle()
                            .fill(ProjectRowView.gold)
                            .frame(width: 8, height: 8)
                            .padding(4)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isSelected ? Color.accentColor : .clear, lineWidth: 3)
                }
            Text(project.title)
                .font(.caption2)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 96)
        }
        .help(project.displayName)
    }
}
