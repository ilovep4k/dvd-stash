import SwiftUI

// Chapter-group picker: set in/out points by clicking the chapter that starts
// each scene. Nothing is selected by default — the first click begins Scene 1
// and every later start drops the following chapters onto their own row, so
// the layout reads one scene per line: [chapter chips…] | scene info on the
// right (number, span, duration, performer with the IAFD picker inside the
// field). Each chip is a rectangle with the chapter's decoded first frame on
// top — a black frame is a fade-in, i.e. a scene start. Frames generate on
// demand (Generate Chapter Frames) and cache locally, so revisits are free.
// The whole title rips once (lossless MakeMKV), then each group is cut out
// with ffmpeg -c copy into <project>/Scenes as its own MKV.
struct ChapterSelectorView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Bindable var session: ChapterRipSession
    @State private var fetchingCredits = false
    @State private var creditsFetchAttempted = false
    /// Why auto-detect did nothing — silence read as a broken button.
    @State private var detectNote: String?
    /// The scene-breakdown reference card, now a popover rather than two
    /// permanent copies of the same table.
    @State private var showBreakdown = false

    // Sized for READING the frame. They were shrunk 25% once to fit more of
    // the title on screen, which optimised for the wrong thing: a chip you
    // cannot tell apart from the next one is not worth the space it saves.
    // Back up 50% from that.
    private static let chipWidth: CGFloat = 140
    private static let frameHeight: CGFloat = 89
    /// Gap between chips — tighter than the gap between scenes, so a scene
    /// reads as one block rather than a wall of evenly spaced squares.
    private static let chipGap: CGFloat = 4
    /// Gap between scene rows. Wider, for the same reason.
    private static let sceneGap: CGFloat = 16

    var body: some View {
        // The whole sheet scrolls — header, hints and controls included. Only
        // the Cancel/Rip footer stays pinned, so a short window can still
        // reach every control instead of clipping them off the bottom.
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    // Pinned. The title selector and the category dropdown are
                    // things you reach for WHILE looking at chapters, and they
                    // used to scroll away the moment you did.
                    heading
                        .padding(.horizontal, 14)
                        .padding(.top, 14)
                        .padding(.bottom, 10)
                        .background(.regularMaterial)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Click the chapter that starts each scene — every scene gets its own row. Right-click a chapter to say what it is: Intro, Trailer, Credits, BTS, Interview, Slide Show, Main Menu, Legal — or Ignore to leave it out.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            actionRow
                            chapterContent
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
                if !viewModel.exportQueue.isEmpty {
                    Divider()
                    exportQueuePanel
                        .frame(width: 260)
                }
            }
            Divider()
            footer
                .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The shared metadata browser writes metadata.md; when it closes, pick
        // up whatever it wrote. Cheaper than a completion handler threaded
        // through the view model, and it also catches the case where the user
        // imported and then closed with the button rather than the toast.
        .onChange(of: viewModel.activeMetadataBrowser == nil) { _, closed in
            if closed { session.reloadCreditsScenes() }
        }
        .sheet(isPresented: Binding(
            get: { session.slideshowState == .ready },
            set: { if !$0 {
                session.slideshowState = .idle
                session.slideshowFrames = []
                session.slideshowSelection = []
            } }
        )) {
            SlideshowPickerSheet(session: session)
        }
    }

    /// 125% leading: the gap BETWEEN lines is a quarter of the type size, so
    /// each line occupies 1.25× its own height. SwiftUI's `lineSpacing` is that
    /// gap in points, which is why it is computed per font size rather than set
    /// once for the sheet.
    private static func leading(_ size: CGFloat) -> CGFloat { size * 0.25 }

    private var heading: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                // No back button needed: the disc's title dropdown lives
                // in the project pane on the left and stays open while
                // the ripper is up, so the next title is one click away.
                Text("Scene Editor")
                    .font(.title.bold())
                    .lineSpacing(Self.leading(28))
                HStack(spacing: 6) {
                    Image(systemName: session.project.source?.kind == .iso ? "opticaldisc" : "folder")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(session.project.title)
                        .font(.title2.weight(.semibold))
                        .lineSpacing(Self.leading(22))
                }
                HStack(spacing: 8) {
                    titlePicker
                    previewTitleButton
                }
                HStack(spacing: 8) {
                    titleCategoryPicker
                    ignoreTitleButton
                }
                featureChecklist
                storeScenesRow
                if let urlString = session.creditsURL, let url = URL(string: urlString) {
                    Link(destination: url) {
                        Label("Credits page", systemImage: "link")
                            .font(.system(size: 12))
                    }
                    .help(urlString)
                }
            }
            Spacer(minLength: 8)
            // The breakdown is a reference card, not part of the work — it
            // used to take a column of the header AND repeat itself under the
            // rows. One button, opened when wanted.
            if !session.creditsScenes.isEmpty {
                Button {
                    showBreakdown.toggle()
                } label: {
                    Label("Scene Breakdown", systemImage: "list.bullet.rectangle")
                }
                .popover(isPresented: $showBreakdown, arrowEdge: .bottom) {
                    breakdownTable
                }
                .help("The scene breakdown for this title — who is in which scene")
            }
            Button {
                viewModel.activeChapterSession = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Close")
        }
    }

    /// Everything the metadata sources said, unmerged.
    private var sources: [SourceRecord] {
        guard let file = session.project.metadataMD,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return SourceSections.parse(text)
    }

    /// What the box says is on this disc, ticked off as titles claim it.
    ///
    /// Not auto-assigned: which of six titles IS the slide show is a question
    /// the box cannot answer, and guessing it would be a confident mistake.
    /// A checklist says what to look for and shows what has been found, which
    /// is the part the box actually knows.
    @ViewBuilder
    private var featureChecklist: some View {
        let raw = sources.first(where: { $0.fields["Features"] != nil })?.fields["Features"]
            ?? SourceSections.record(named: "Empire", in: sources)?.fields["Features"]
        let expected = DiscFeature.read(DiscFeature.split(raw ?? "")).expected
        if !expected.isEmpty {
            let claimed = claimedCategories
            HStack(spacing: 8) {
                Text("Box lists:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(expected, id: \.self) { category in
                    let done = claimed.contains(category)
                    Label(category.label, systemImage: done ? "checkmark.circle.fill" : "circle")
                        .font(.caption2)
                        .foregroundStyle(done ? Color.green : Color.secondary)
                }
            }
            .help("From AdultEmpire's Features list. Ticked once some title on this disc is marked as that.")
        }
    }

    /// Categories already assigned to any title on this disc.
    private var claimedCategories: Set<TitleCategory> {
        var found: Set<TitleCategory> = [session.titleCategory]
        for title in session.project.scan?.titles ?? [] where title.index != session.title.index {
            if let saved = RipChoicesStore.load(folder: session.project.folderURL,
                                          disc: session.choicesDisc, title: title.index)?
                .titleCategory, let category = TitleCategory(rawValue: saved) {
                found.insert(category)
            }
        }
        return found
    }

    /// The store's own scene list, offered as boundaries.
    ///
    /// AdultEmpire's preview stills are named with their timecode in the film,
    /// so each scene comes with an upper bound on where it starts — a
    /// measurement, where fade-in detection is an inference. Measured on
    /// Night Shift 34, every boundary this produces is one that was picked by
    /// hand from the chips.
    @ViewBuilder
    private var storeScenesRow: some View {
        let scenes = (SourceSections.record(named: "AdultEmpire", in: sources)?.scenes ?? [])
            .filter { $0.startsBefore != nil }
        if !scenes.isEmpty, session.titleCategory.marksScenes {
            HStack(spacing: 8) {
                Button {
                    applyStoreScenes(scenes)
                } label: {
                    Label("Use AdultEmpire's \(scenes.count) scenes", systemImage: "text.badge.checkmark")
                }
                .controlSize(.small)
                .help("Set a boundary at the chapter each listed scene starts in, and name it from that scene's cast")
                Text(scenes.compactMap(\.title).prefix(2).joined(separator: ", ") + "…")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func applyStoreScenes(_ scenes: [SourceRecord.Scene]) {
        let durations = session.title.chapters.map(\.duration)
        let starts = scenes.compactMap(\.startsBefore)
        let chapters = SceneStartMapping.boundaries(forStarts: starts, chapterDurations: durations)
        guard !chapters.isEmpty else { return }
        session.sceneStarts = Set(chapters)
        // Each boundary takes its scene's cast, in the same order.
        for (chapter, scene) in zip(chapters, scenes.sorted { ($0.startsBefore ?? 0) < ($1.startsBefore ?? 0) }) {
            let names = scene.performers.components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !names.isEmpty { session.performersByStart[chapter] = names }
        }
        session.saveChoices()
        detectNote = "Set \(chapters.count) boundaries from AdultEmpire — check them against the frames."
    }

    /// Watch the title itself before deciding anything about it. In-app: the
    /// embedded engine reads the ISO directly, so this no longer hands the disc
    /// to VLC.app and loses the window.
    private var previewTitleButton: some View {
        Button {
            viewModel.previewTitle(project: session.project, title: session.title.index)
        } label: {
            Image(systemName: "play.circle")
                .font(.title3)
        }
        .buttonStyle(.borderless)
        .help("Play this title in the preview panel")
    }

    /// What this whole title IS. Changing it changes what the outputs are
    /// called and, for Menu and DVD Photos, what the work below even is.
    private var titleCategoryPicker: some View {
        Picker("", selection: Binding(
            get: { session.titleKind },
            set: {
                guard $0 != session.titleKind else { return }
                session.titleKind = $0
            }
        )) {
            ForEach(TitleKind.allCases, id: \.self) { kind in
                Label(kind.label, systemImage: kind.symbol).tag(kind)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .help("Main Title: cuts into Scenes. Bonus Scene and categories like Interview, BTS, "
              + "Intro, Outro, Trailer, Credits: cut the same way but named after themselves. "
              + "Menu: saves the title whole. Slide Show: snapshots stills instead of video. "
              + "Ignore: hidden from the display.")
    }

    /// Ignore this whole title, in one click.
    ///
    /// Ignore already lives in the Kind menu, but it is the answer you reach
    /// for at a different moment from every other entry there: the other kinds
    /// are decided by watching the title, and this one is decided the second
    /// you see it — ten seconds long, or a menu loop. A decision that fast
    /// should not cost opening a menu and reading eleven options.
    ///
    /// It toggles, because pressing it on the wrong title has to be
    /// undoable without hunting for which kind it used to be.
    private var ignoreTitleButton: some View {
        let ignored = session.titleKind == .junk
        return Button {
            // Un-ignoring restores the disc's own answer: the longest title is
            // the feature, anything else is a bonus scene.
            session.titleKind = ignored
                ? (session.project.scan?.mainFeature == session.title.index ? .feature : .scene)
                : .junk
        } label: {
            Label(ignored ? "Ignored" : "Ignore Title",
                  systemImage: ignored ? "eye.slash.fill" : "eye.slash")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(ignored ? .orange : nil)
        .help(ignored ? "This title is ignored — greyed out in the list above, and nothing is ripped from it. Click to bring it back."
                      : "Mark this title as nothing worth keeping. It greys out in the list above and no rip touches it.")
    }

    /// The batch being assembled, across titles and discs. It lives on the
    /// view model, so it survives closing this window and reopening it on a
    /// different title — which is the whole point of gathering before running.
    private var exportQueuePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Export Queue")
                    .font(.headline)
                Spacer()
                Text("\(viewModel.exportQueue.reduce(0) { $0 + $1.sceneCount }) scenes")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(viewModel.exportQueue) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .top, spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.projectTitle)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    Text("Title \(item.titleIndex) · \(item.sceneCount) scene\(item.sceneCount == 1 ? "" : "s")")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if !item.performers.isEmpty {
                                        Text(item.performers)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 4)
                                Button {
                                    viewModel.removeFromExportQueue(item.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Take this title out of the queue")
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(10)
            }
            Divider()
            Button {
                viewModel.startExportQueue()
            } label: {
                Label("Start \(viewModel.exportQueue.count) Title\(viewModel.exportQueue.count == 1 ? "" : "s")",
                      systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(12)
            .help("Rip every queued title — one disc pass each, however many scenes come out")
        }
        .background(.quaternary.opacity(0.18))
    }

    /// Which title of the disc this is — a real control, not a grey caption.
    /// Switching reopens the picker on that title; every choice is already
    /// saved per title, so nothing is lost going back and forth.
    @ViewBuilder
    private var titlePicker: some View {
        let titles = session.project.scan?.titles ?? []
        let main = session.project.scan?.mainFeature
        if titles.count > 1 {
            Picker("", selection: Binding(
                get: { session.title.index },
                set: { index in
                    guard index != session.title.index,
                          let next = titles.first(where: { $0.index == index }) else { return }
                    viewModel.openChapterPicker(project: session.project, title: next)
                }
            )) {
                ForEach(titles, id: \.index) { title in
                    Text("Title \(title.index)\(title.index == main ? " (main)" : "")"
                         + " — \(timeString(title.duration)), \(title.chapters.count) chapters")
                        .tag(title.index)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
            .help("Switch to another title on this disc")
        } else {
            Text("Title \(session.title.index) — \(session.title.chapters.count) chapters, \(timeString(session.title.duration))")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
    }

    /// Scene rows (or the unselected chapter flow) plus the IAFD breakdown.
    @ViewBuilder
    private var chapterContent: some View {
        VStack(alignment: .leading, spacing: Self.sceneGap) {
            if session.titleCategory.isPhotos {
                PhotoSnapshotPanel(session: session)
            } else if session.titleCategory.isWholeTitle {
                Text("Saved whole — a menu has no scenes to find, so the title goes out in "
                     + "one piece as “\(session.project.title) - Menu”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(Self.leading(11))
            } else if session.groups.isEmpty {
                Text("No \(session.titleCategory.unit.lowercased())s yet — click the chapter "
                     + "that starts \(session.titleCategory.unit) 1.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                chipFlow(session.title.chapters, state: .available)
            } else {
                if !unclaimedChapters.isEmpty {
                    let unit = session.titleCategory.unit.lowercased()
                    excludedSection(unclaimedChapters,
                                    label: "Not in any \(unit) yet — click one to start a \(unit), "
                                         + "or right-click to say what it is")
                }
                ForEach(session.groups) { group in
                    groupRow(group)
                }
                // Ghosted, at the bottom, in sequence order — a chapter you
                // dropped stays VISIBLE. The old behaviour made it vanish,
                // which reads identically to it never having existed.
                if !ignoredChapters.isEmpty {
                    excludedSection(ignoredChapters, label: "Ignored — not ripped")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            Button("Cancel") {
                viewModel.activeChapterSession = nil
            }
            .keyboardShortcut(.cancelAction)
            Button("Reset", role: .destructive) {
                session.resetChoices()
                detectNote = nil
            }
            .disabled(session.sceneStarts.isEmpty && session.performersByStart.isEmpty
                      && session.ignoreFrom == nil)
            .help("Clear every scene start, the ignore point, and the performers filled in from the breakdown")
            Spacer()
            Button("Rip Full Title to Scrub…") {
                viewModel.startFullTitleRip(session)
            }
            .help("Rip the whole title as one lossless MKV (~a minute), then review every boundary frame-by-frame in the Scene Marker Editor before splitting")
            Button("Add \(session.groups.count) Scene\(session.groups.count == 1 ? "" : "s") to Export Queue") {
                viewModel.enqueueExport(session)
            }
            .disabled(session.groups.isEmpty)
            .help("Gather scenes from as many titles as you like, then start the whole batch at once")
            // Save without ripping, and now the rightmost, blue, default
            // button. Boundaries already autosave as they are clicked, so this
            // button's real job is to be the moment you can point at: it says
            // the plan is finished, names what it wrote, and sends you back to
            // the project where the scenes are now listed.
            //
            // The default action moved here WITH the colour rather than being
            // left on Export. On macOS the blue button is the one Return
            // presses; a blue button that Return ignores, sitting beside a
            // plain one that it triggers, is how you queue a rip you meant to
            // save. Saving is also the safer thing for Return to do.
            Button("Save \(session.groups.count) Scene\(session.groups.count == 1 ? "" : "s")") {
                viewModel.saveScenePlan(session)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(session.groups.isEmpty)
            .help("Write these scenes to rip-choices.json and list them on the project page. Nothing is ripped.")
        }
    }

    // MARK: - Action row (frame generation)

    @ViewBuilder
    private var actionRow: some View {
        HStack(spacing: 10) {
            // Only a title that gets cut into parts has boundaries to detect.
            if session.titleCategory.marksScenes {
                switch session.thumbsState {
                case .idle:
                    // Frames auto-generate on open; idle only flashes by (or means
                    // the project has no source at all).
                    EmptyView()
                case .loading:
                    // This IS a disc read — the frames are decoded off the ISO
                    // one cell at a time. Say so.
                    LoadingDiscView(detail: "Frame \(session.chapterThumbs.count) of \(session.title.chapters.count)")
                case .ready:
                    Button {
                        detectNote = session.autoDetectScenes() ? nil
                            : "No fade-ins in these frames — click the chapter that starts each part."
                    } label: {
                        Label("Auto-Detect \(session.titleCategory.unit)s", systemImage: "wand.and.stars")
                    }
                    .disabled(!session.canAutoDetect)
                    .help("Starts = chapters whose first frame is black (the fade-in) and that run at least a minute; a trailing short black chapter becomes the ignored credits")
                    if let detectNote {
                        Text(detectNote)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                case .unavailable(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // "Extract Slideshow Photos" used to live here. It only ever
            // applied to a photo-gallery title, and on this library it returned
            // a single frame — a button that looks broken because it is being
            // asked to guess where the stills are. Marking the TITLE as DVD
            // Photos now opens a player you snapshot by hand, which always
            // works because a person is deciding what a photo is.
            Spacer()
            if session.creditsScenes.isEmpty {
                if fetchingCredits {
                    ProgressView()
                        .controlSize(.small)
                } else if creditsFetchAttempted {
                    Text("No exact match")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    fetchCreditsScenes()
                } label: {
                    Label("Find Metadata", systemImage: "magnifyingglass")
                }
                .disabled(fetchingCredits)
                .help("Browse for this title's page and import its scene breakdown into the picker (also saved to metadata.md)")
            }
        }
    }

    /// In-picker metadata lookup. One free shot at the series-aware exact match
    /// (no UI, and it costs a second), then the SAME browser every other
    /// scraper entry point in the app opens.
    ///
    /// This used to fall back to its own search-and-pick sheet, which meant two
    /// different lookup UIs to learn and — worse — the sheet drove the direct
    /// URLSession search, the exact path Cloudflare now 403s. The browser
    /// carries the persistent session that actually works, so a miss lands
    /// somewhere useful instead of on an empty result list.
    private func fetchCreditsScenes() {
        if creditsFetchAttempted {
            viewModel.activeMetadataBrowser = session.project
            return
        }
        fetchingCredits = true
        Task {
            await viewModel.autoFetchCredits(for: session.project)
            session.reloadCreditsScenes()
            fetchingCredits = false
            creditsFetchAttempted = true
            if session.creditsScenes.isEmpty {
                viewModel.activeMetadataBrowser = session.project
            }
        }
    }

    // MARK: - Sections

    /// Chapters before the first scene start — excluded from the rip.
    /// Chapters no group has taken and nothing has been said about. Not
    /// "before Scene 1" any more — with categories, unclaimed material can sit
    /// anywhere in the title.
    private var unclaimedChapters: [HandBrakeChapter] {
        let claimed = Set(session.groups.flatMap { Array($0.range) })
        return session.title.chapters.filter {
            !claimed.contains($0.index) && session.category(of: $0.index) == nil
        }
    }

    /// Everything marked ignore, including the tail cut off by `ignoreFrom`.
    private var ignoredChapters: [HandBrakeChapter] {
        let ignored = Set(session.ignoredChapters)
        return session.title.chapters.filter { ignored.contains($0.index) }
    }

    private func chapters(in range: ClosedRange<Int>) -> [HandBrakeChapter] {
        session.title.chapters.filter { range.contains($0.index) }
    }

    /// One scene per row: the chapter thumbnails lead on the left, the scene
    /// info (number, span, performers) sits to the right of them. Below
    /// ~520 pt of row width the two stack instead of clipping.
    private func groupRow(_ group: ChapterGroup) -> some View {
        // Number, span and performers go UNDER the frames, not beside them:
        // the chips are what the eye is scanning, and a fixed info column on
        // the right was taking 215 pt away from them on every row.
        VStack(alignment: .leading, spacing: 8) {
            sceneFrames(group)
            sceneInfo(group)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    /// A scene's frames, in time order: its chapters, plus enough filler to
    /// see what is actually in it.
    ///
    /// The chapter chips are unchanged — same size, same click, same
    /// right-click. The filler frames sit between them and take no input;
    /// they exist because a nine-minute scene made of one chapter showed one
    /// frame, of its fade-in, which is black.
    @ViewBuilder
    private func sceneFrames(_ group: ChapterGroup) -> some View {
        let points = SceneFramePoints.points(chapters: session.title.chapters, range: group.range)
        let inScene = chapters(in: group.range)
        if points.allSatisfy(\.isChapterStart) {
            chipFlow(inScene, state: nil)   // enough chapters already
        } else {
            FlowRow(spacing: Self.chipGap) {
                ForEach(points, id: \.self) { point in
                    if point.isChapterStart, let chapter = inScene.first(where: { $0.index == point.chapter }) {
                        chapterChip(chapter, state: derivedState(of: chapter.index))
                    } else {
                        fillerFrame(point)
                    }
                }
            }
        }
    }

    /// One in-between frame. Deliberately inert: it is evidence, not a control.
    private func fillerFrame(_ point: SceneFramePoints.Point) -> some View {
        let thumb = point.offset == 0
            ? session.chapterThumbs[point.chapter]
            : session.scrubFrames[point.chapter]?[point.offset]
        return VStack(spacing: 2) {
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.35))
                if let thumb, let image = NSImage(contentsOf: thumb.url) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .libraryBlur(width: Self.chipWidth)
                } else {
                    SpinningDisc(size: 24)
                }
            }
            .frame(width: Self.chipWidth, height: Self.frameHeight)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            Text(shortTime(Double(point.offset)))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .opacity(thumb == nil ? 0.5 : 0.85)
        .help("Preview — \(shortTime(Double(point.offset))) into chapter \(point.chapter)")
        .task(id: "\(point.chapter)-\(point.offset)") {
            await viewModel.ensureScrubFrame(session: session, chapter: point.chapter,
                                             offset: point.offset)
        }
    }

    /// The IAFD scene breakdown, floating. One table now, not two: this used
    /// to be a truncated crib sheet in the header AND a full copy under the
    /// rows, which meant scrolling past the same information to reach the work.
    /// "Set start" adds that scene — pick the chapter it begins at and the
    /// scene's performer rides along as the group's name.
    private var breakdownTable: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("IAFD Scene Breakdown")
                .font(.headline)
                .lineSpacing(Self.leading(13))
            Text("Set a start to add that scene at a chapter, named after it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(session.creditsScenes, id: \.number) { scene in
                        HStack(spacing: 8) {
                            Text("Scene \(scene.number)")
                                .font(.caption.weight(.medium))
                                .frame(width: 56, alignment: .leading)
                            Text(ChapterRipSession.cast(of: scene)?.joined(separator: ", ")
                                 ?? scene.femalePerformer)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Menu("Set start…") {
                                ForEach(session.title.chapters, id: \.index) { chapter in
                                    Button(chapterMenuLabel(chapter)) {
                                        session.sceneStarts.insert(chapter.index)
                                        session.performersByStart[chapter.index] =
                                            ChapterRipSession.cast(of: scene) ?? []
                                        session.saveChoices()
                                    }
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("Add a scene starting at a chapter, named after this IAFD scene")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            .frame(maxHeight: 320)
        }
        .padding(12)
        .frame(width: 340)
    }

    private func sceneInfo(_ group: ChapterGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // "Intro" / "Trailer" / "BTS" rather than a scene number —
                // these are content, they just aren't Scene N.
                Text(group.label)
                    .font(.headline)
                if let category = group.category {
                    Image(systemName: category.symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // Watch the boundary rather than infer it from one frame —
                // opens the disc in VLC at this scene's first chapter.
                Button {
                    viewModel.playDisc(project: session.project,
                                        title: session.title.index,
                                        chapter: group.range.lowerBound)
                } label: {
                    Image(systemName: "play.circle")
                }
                .buttonStyle(.borderless)
                .help("Play this part's first chapter in the preview panel")
            }
            Text(group.range.lowerBound == group.range.upperBound
                 ? "Chapter \(group.range.lowerBound) — \(timeString(group.duration))"
                 : "Chapters \(group.range.lowerBound)–\(group.range.upperBound) — \(timeString(group.duration))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            ForEach(group.performers.indices, id: \.self) { slot in
                performerField(group, slot: slot)
            }
            Button {
                session.addPerformerSlot(forStart: group.range.lowerBound, current: group.performers)
            } label: {
                Label("Add Performer", systemImage: "plus.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Another performer in this scene — extra names join the filename with &")
        }
        .padding(.top, 2)
    }

    /// One performer field with the picker INSIDE it — type a name (known
    /// names snap to canonical casing) or pick from the dropdown: the IAFD
    /// scene breakdown, then the movie's full cast (males marked ♂).
    private func performerField(_ group: ChapterGroup, slot: Int) -> some View {
        let start = group.range.lowerBound
        return HStack(spacing: 4) {
            TextField("Performer", text: Binding(
                get: { slot < group.performers.count ? group.performers[slot] : "" },
                set: { session.setPerformer($0, forStart: start, slot: slot, current: group.performers) }
            ))
            .textFieldStyle(.plain)
            if !session.creditsScenes.isEmpty || !session.creditsPerformers.isEmpty || !session.defaultPerformer.isEmpty {
                Menu {
                    performerMenuItems(start: start, slot: slot, current: group.performers)
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Pick from the IAFD scene breakdown or the full cast")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.background.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary, lineWidth: 1))
    }

    @ViewBuilder
    private func performerMenuItems(start: Int, slot: Int, current: [String]) -> some View {
        if !session.creditsScenes.isEmpty {
            Section("Scene Breakdown") {
                ForEach(session.creditsScenes, id: \.number) { scene in
                    Button("Scene \(scene.number) — \(scene.femalePerformer)") {
                        session.setPerformer(scene.femalePerformer, forStart: start, slot: slot, current: current)
                    }
                }
            }
        }
        if !session.creditsPerformers.isEmpty {
            Section("All Performers") {
                let cast = session.creditsPerformers.filter(\.female) + session.creditsPerformers.filter { !$0.female }
                ForEach(cast, id: \.name) { person in
                    Button(person.female ? person.name : "\(person.name)  ♂") {
                        session.setPerformer(person.name, forStart: start, slot: slot, current: current)
                    }
                }
            }
        }
        if !session.defaultPerformer.isEmpty {
            Divider()
            Button(session.defaultPerformer) {
                session.setPerformer(session.defaultPerformer, forStart: start, slot: slot, current: current)
            }
        }
    }

    private func chapterMenuLabel(_ chapter: HandBrakeChapter) -> String {
        let name = chapter.name?.trimmingCharacters(in: .whitespaces) ?? ""
        let base = "Chapter \(chapter.index) — \(shortTime(chapter.duration))"
        return name.isEmpty ? base : "\(base) — \(name)"
    }

    private func excludedSection(_ chapters: [HandBrakeChapter], label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            chipFlow(chapters, state: .excluded)
        }
    }

    /// Wrapping flow of chapter chips. `state: nil` = derive per chip
    /// (start vs member inside a group).
    private func chipFlow(_ chapters: [HandBrakeChapter], state: ChipState?) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.chipWidth), spacing: Self.chipGap, alignment: .top)],
                  alignment: .leading, spacing: Self.chipGap) {
            ForEach(chapters, id: \.index) { chapter in
                chapterChip(chapter, state: state ?? derivedState(of: chapter.index))
            }
        }
    }

    // MARK: - Chips

    /// start = begins a scene; member = inside a scene; available = no scenes
    /// defined yet; excluded = not part of the rip.
    private enum ChipState { case start, member, available, excluded }

    private func derivedState(of chapterIndex: Int) -> ChipState {
        for group in session.groups where group.range.contains(chapterIndex) {
            return chapterIndex == group.range.lowerBound ? .start : .member
        }
        return .excluded
    }

    private func chapterChip(_ chapter: HandBrakeChapter, state: ChipState) -> some View {
        let name = chapter.name?.trimmingCharacters(in: .whitespaces) ?? ""
        // Not a Button — the scrub arrows inside the frame are buttons of
        // their own, and nested buttons swallow each other's clicks.
        return VStack(spacing: 3) {
            frameView(chapter)
            HStack(spacing: 6) {
                Text("\(chapter.index)")
                    .font(.callout)
                    .fontWeight(state == .start ? .bold : .medium)
                Text(shortTime(chapter.duration))
                    .font(.caption2)
                    .foregroundStyle(state == .start ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            if !name.isEmpty {
                Text(name)
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(state == .start ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
            }
        }
        .padding(4)
        .frame(width: Self.chipWidth)
        .background(chipBackground(state), in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(state == .start ? .white : .primary)
        .opacity(state == .excluded ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            session.toggleBoundary(at: chapter.index)
        }
        .contextMenu {
            // A still frame tells you a scene starts here; it can't tell you
            // WHAT starts here. VLC opens the disc at this exact chapter so
            // the boundary can be judged on the moving picture.
            Button("Play from here") {
                viewModel.playDisc(project: session.project,
                                    title: session.title.index,
                                    chapter: chapter.index)
            }
            Divider()
            // What this chapter IS. A DVD title is not all film: a studio
            // trailer at the front, a promo bumper dropped between two scenes,
            // credits at the end. Naming them keeps them out of the scene
            // numbering instead of shifting every real scene by one.
            Section("This chapter is") {
                Button {
                    session.setCategory(nil, for: chapter.index)
                } label: {
                    Label("Scene material",
                          systemImage: session.category(of: chapter.index) == nil ? "checkmark" : "film")
                }
                ForEach(ChapterCategory.offered, id: \.self) { category in
                    Button {
                        session.setCategory(category, for: chapter.index)
                    } label: {
                        Label(category.label,
                              systemImage: session.category(of: chapter.index) == category
                                  ? "checkmark" : category.symbol)
                    }
                }
            }
            Divider()
            if session.ignoreFrom == chapter.index {
                Button("Include from here again") {
                    session.ignoreFrom = nil
                    session.saveChoices()
                }
            } else {
                Button("Ignore from here on (outro/credits)") {
                    session.ignoreFrom = chapter.index
                    session.saveChoices()
                }
            }
        }
        .help(helpText(chapter: chapter, name: name))
    }

    /// Says what the chip is AND what right-click offers, so the category
    /// menu is discoverable without hunting for it.
    private func helpText(chapter: HandBrakeChapter, name: String) -> String {
        var parts: [String] = []
        if !name.isEmpty { parts.append(name) }
        if let category = session.category(of: chapter.index) {
            parts.append(category == .ignore
                         ? "Ignored — not ripped"
                         : "\(category.label) — ripped under its own name")
        }
        parts.append("Click to toggle a scene start; right-click to say what this chapter is")
        return parts.joined(separator: " · ")
    }

    private func chipBackground(_ state: ChipState) -> Color {
        switch state {
        case .start: .accentColor
        case .member: .clear
        case .available: Color.secondary.opacity(0.08)
        case .excluded: Color.secondary.opacity(0.06)
        }
    }

    /// The chapter's decoded frame — the rectangle above the numbers. Black =
    /// fade-in = a scene start you can spot at a glance. Once a frame exists,
    /// the right arrow steps +1 s (decoding a fresh frame per press) and the
    /// left arrow walks back — for peeking past a dissolve without ripping.
    @ViewBuilder
    private func frameView(_ chapter: HandBrakeChapter) -> some View {
        let offset = session.scrubOffset[chapter.index] ?? 0
        let scrubbing = session.scrubBusy.contains(chapter.index)
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(.black.opacity(0.85))
            if let thumb = session.displayedThumb(for: chapter.index),
               let image = CoverThumbs.thumbnail(for: thumb.url, maxPixel: 256) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .libraryBlur(width: Self.chipWidth - 8)
                    .frame(width: Self.chipWidth - 8, height: Self.frameHeight)
                    .clipped()
            }
            if scrubbing || (session.thumbsState == .loading && session.chapterThumbs[chapter.index] == nil) {
                SpinningDisc(size: 26)
            } else if session.chapterThumbs[chapter.index] == nil {
                Image(systemName: "film")
                    .foregroundStyle(.tertiary)
            }
            if session.chapterThumbs[chapter.index] != nil {
                let playing = session.playingChapter == chapter.index
                HStack {
                    if offset > 0 {
                        scrubArrow("chevron.compact.left") {
                            viewModel.stepChapterFrame(for: session, chapter: chapter.index, delta: -1)
                        }
                    }
                    Spacer()
                    scrubArrow("chevron.compact.right") {
                        viewModel.stepChapterFrame(for: session, chapter: chapter.index, delta: 1)
                    }
                }
                .padding(.horizontal, 2)
                Button {
                    viewModel.togglePlayChapter(for: session, chapter: chapter.index)
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(3)
                .help("Flip-book play this chapter (frames decode live off the disc)")
                if offset > 0 {
                    Text("+\(offset)s")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(.black.opacity(0.55), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(3)
                }
                ChipTimeline(fraction: chapter.duration > 0 ? min(1, Double(offset) / chapter.duration) : 0) { fraction in
                    viewModel.scrubChapterFrame(for: session, chapter: chapter.index,
                                                toSecond: Int(fraction * chapter.duration))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .frame(width: Self.chipWidth - 8, height: Self.frameHeight)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func scrubArrow(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 15, height: 32)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
    }

    private func timeString(_ seconds: Double) -> String {
        let t = Int(seconds)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }

    private func shortTime(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Thin seek bar along the bottom of a chip frame: shows how far into the
/// chapter the displayed frame is, and click/drag jumps anywhere — deep
/// positions decode via byte-proportional seek so it's fast at any depth.
///
/// Resting the pointer somewhere on the bar decodes that frame too, after
/// `dwellSeconds`. Sweeping across decodes NOTHING: every mouse move cancels
/// the pending decode, so only actually stopping asks the disc for anything.
/// Same call as a click — a hovered frame is not a preview that vanishes, it
/// is where you scrubbed to.
private struct ChipTimeline: View {
    let fraction: Double
    let onSeek: (Double) -> Void

    /// Long enough that reading the bar isn't a decode, short enough that it
    /// feels like the frame followed the pointer.
    private static let dwellSeconds = 0.5

    @State private var dwell: Task<Void, Never>?
    /// Where the pointer is, so the bar shows the frame it is offering. A
    /// feature whose entire trigger is "wait" needs to look like it is waiting.
    @State private var hoverFraction: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(.white.opacity(hoverFraction == nil ? 0.25 : 0.4))
                Rectangle()
                    .fill(.white.opacity(0.9))
                    .frame(width: max(0, geo.size.width * fraction))
                if let hoverFraction {
                    Rectangle()
                        .fill(.white)
                        .frame(width: 2)
                        .offset(x: geo.size.width * hoverFraction - 1)
                }
            }
            .frame(height: 3)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        onSeek(min(max(0, value.location.x / max(geo.size.width, 1)), 1))
                    }
            )
            .onContinuousHover { phase in
                dwell?.cancel()
                guard case .active(let point) = phase else {
                    dwell = nil
                    hoverFraction = nil
                    return
                }
                let target = min(max(0, point.x / max(geo.size.width, 1)), 1)
                hoverFraction = target
                dwell = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(Self.dwellSeconds))
                    guard !Task.isCancelled else { return }
                    onSeek(target)
                }
            }
            // A chip scrolled off screen while its dwell was pending would
            // otherwise decode a frame nobody is looking at.
            .onDisappear {
                dwell?.cancel()
                dwell = nil
                hoverFraction = nil
            }
        }
        .frame(height: 10)   // generous hit area, 3 px visual
    }
}

/// Slideshow-photo picker: every unique frame the scene-change pass found,
/// all selected by default — uncheck the junk (black frames, duplicates)
/// and the keepers save to Screens/ as "{Title} - Photo NN.jpg".
struct SlideshowPickerSheet: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    @Bindable var session: ChapterRipSession

    var body: some View {
        VStack(spacing: 12) {
            Text("Slideshow Photos — Title \(session.title.index)")
                .font(.headline)
            Text("All \(session.slideshowFrames.count) frames are selected — uncheck black frames or duplicates, then save. Photos land in Screens/ as \"\(session.project.title) - Photo NN.jpg\".")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 10)], spacing: 10) {
                    ForEach(session.slideshowFrames, id: \.self) { frame in
                        frameCell(frame)
                    }
                }
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                let count = session.slideshowSelection.count
                Button("Save \(count) Photo\(count == 1 ? "" : "s")") {
                    viewModel.saveSlideshowPhotos(for: session)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(count == 0)
            }
        }
        .padding(16)
        .frame(width: 660, height: 540)
    }

    private func frameCell(_ frame: URL) -> some View {
        let selected = session.slideshowSelection.contains(frame)
        return ZStack(alignment: .topTrailing) {
            if let image = CoverThumbs.thumbnail(for: frame, maxPixel: 360) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .libraryBlur(width: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .frame(height: 110)
            }
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .padding(5)
                .background(.black.opacity(0.001))
        }
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
        .opacity(selected ? 1 : 0.45)
        .contentShape(Rectangle())
        .onTapGesture {
            if selected {
                session.slideshowSelection.remove(frame)
            } else {
                session.slideshowSelection.insert(frame)
            }
        }
        .help(frame.lastPathComponent)
    }
}
