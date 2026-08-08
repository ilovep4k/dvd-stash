import SwiftUI
import UniformTypeIdentifiers

// Three-pane project browser: sidebar (library + jobs) | detail | workspace.
// The scene marker editor takes over the detail pane when a session is active.
//
// Responsive by width, measured on the window itself:
//   wide (≥1180)   all three panes side by side
//   medium (<1180) library leaves the layout and becomes a floating overlay
//                  panel (toolbar button / ⌘1) so the content keeps its room
//   narrow (<860)  project + workspace collapse into tabs, one at a time
// Every pane minimum fits inside the window minimum, so nothing gets clipped
// at the edges no matter how far the window is squished.
struct ContentView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Environment(\.openWindow) private var openWindow

    private let settings = AppSettings.shared

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var floatingLibrary = false
    @State private var jobPendingRemoval: ConversionJob?
    /// One welcome, ever: shown on the first unlock with zero metadata
    /// plugins installed, never again once dismissed. Settings and the Find
    /// Metadata empty state are the permanent paths.
    @AppStorage("pluginWelcomeShown") private var pluginWelcomeShown = false
    @State private var showPluginWelcome = false
    /// Same UserDefaults key every image view reads, so toggling here redraws
    /// all of them without a notification of its own.
    @AppStorage("blurCovers") private var blurCovers = false
    var body: some View {
        @Bindable var vm = viewModel

        GeometryReader { geo in
            let floatLibrary = geo.size.width < 1180
            // Under 860 the window is too narrow for the floating library
            // to sit beside the page without covering it.
            let tabbed = geo.size.width < 860

            NavigationSplitView(columnVisibility: $columnVisibility) {
                ProjectBrowserView()
                    .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 420)
            } detail: {
                VStack(spacing: 0) {
                    if tabbed {
                        // One pane, nothing to tab between — the preview and
                        // the ripper are both windows over the top now.
                        detailContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        // No preview rail: previews float over the app now, so
                        // the DVD page gets the whole width instead of living
                        // beside 400 pt that was empty most of the time. The
                        // queue floats for the same reason — see below.
                        detailContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    if settings.showStatusBar {
                        StatusBarView()
                    }
                }
                .overlay(alignment: .topLeading) {
                    if floatLibrary && floatingLibrary {
                        ProjectBrowserView()
                            .frame(width: 320)
                            .frame(maxHeight: .infinity)
                            .floatingCard()
                            .padding(10)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                }
                // No queue panel in here at all any more. It was a docked
                // column, then a floating card, and both were a second list
                // of the same work with a second door onto it. It is a section
                // of the Activity window now (⌘L) — one place that answers
                // "what is this machine doing", in its own window, where it
                // can be left open on a second display while the app is used.
                //
                // The toast stays. It is not a third list: it is a peek at the
                // newest lines that shows itself when work starts and leaves
                // ten seconds after it stops.
                .overlay(alignment: .bottomTrailing) { ActivityToast() }
                .animation(.easeInOut(duration: 0.18), value: floatingLibrary)
            }
            .onChange(of: floatLibrary, initial: true) { _, isFloating in
                // Out of the layout when floating, so the remaining panes get
                // the full width instead of being cropped.
                columnVisibility = isFloating ? .detailOnly : .all
                if !isFloating { floatingLibrary = false }
            }
        }
        .frame(minWidth: 720, minHeight: 520)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    floatingLibrary.toggle()
                } label: {
                    Label("Library", systemImage: "sidebar.leading")
                }
                .help("Show the library as a floating panel (⌘1)")
                .keyboardShortcut("1")
            }
            // Three things and the bell. What came off, and why:
            //
            //   Clear Completed — a permanently greyed X that only ever means
            //     something inside the Activity window, which has its own.
            //   Add ISO — this library is filled in Finder and then rescanned.
            //     The button has never been the way anything got in.
            //   Scene Editor — opens a loose video file in the marker editor,
            //     a path that predates the library browser. The code stays;
            //     the button doesn't, until somebody wants it back.
            //
            // The queue's button goes too: it lives in the Activity window now
            // (⌘L) rather than being a second list with a second door.
            // Ordered by URGENCY, counted from the RIGHT EDGE inwards, because
            // that corner is the shortest reach and the two controls you grab
            // in a hurry belong closest to it. So, right to left: Lock, then
            // the eye, then Activity, then Export Queue, then the bell — which
            // means declaring them here in the opposite order.
            ToolbarItemGroup(placement: .primaryAction) {
                // Furthest from the corner: nothing here is urgent.
                NotificationBell()

                Button {
                    openWindow(id: "queue")
                } label: {
                    Label("Export Queue", systemImage: "film.stack")
                }
                .help("What is waiting to be made: gathered titles, queued jobs, masters owed an MP4 (⌘E)")

                Button {
                    openWindow(id: "activity")
                } label: {
                    Label("Activity", systemImage: "list.bullet.rectangle")
                }
                .help("Everything queued, running and finished — rips, encodes and organizes (⌘L)")

                // The two that get grabbed because somebody just walked in.
                // Same reflex at two strengths: blur it, or put the whole
                // thing behind the PIN. Both were buried before — the eye in
                // Settings, the lock in a menu nobody opens.
                Button {
                    blurCovers.toggle()
                } label: {
                    Label(blurCovers ? "Show Artwork" : "Blur Artwork",
                          systemImage: blurCovers ? "eye.slash" : "eye")
                }
                .help(blurCovers ? "Artwork is blurred — click to show it"
                                 : "Blur every cover, disc, still and photo")

                // Hard against the corner: the fastest thing to hit.
                Button {
                    AppLock.shared.lock()
                } label: {
                    Label("Lock", systemImage: "lock.fill")
                }
                .help("Lock the library behind the PIN (⌘⇧L). Blurs the artwork too, so unlocking "
                      + "doesn't light the screen back up while somebody is still standing there.")
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            viewModel.handleDrop(providers: providers)
            return true
        }
        .confirmationDialog(
            "Stop \(jobPendingRemoval?.displayName ?? "this job")?",
            isPresented: Binding(get: { jobPendingRemoval != nil },
                                 set: { if !$0 { jobPendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Stop and Remove", role: .destructive) {
                if let job = jobPendingRemoval { viewModel.removeJob(job) }
                jobPendingRemoval = nil
            }
            Button("Keep Working", role: .cancel) { jobPendingRemoval = nil }
        } message: {
            Text("It's still running. Whatever it has read from the disc so far is lost.")
        }
        // DVDPickerView is built and working but nothing opens it — the
        // sidebar is the front door again. Set showDVDPicker = true anywhere
        // to bring the picker back.
        .sheet(isPresented: $vm.showDVDPicker) {
            DVDPickerView()
        }
        .sheet(isPresented: $showPluginWelcome, onDismiss: { pluginWelcomeShown = true }) {
            PluginWelcomeSheet()
        }
        .onAppear {
            if !pluginWelcomeShown && ScraperEngine.shared.definitions().isEmpty {
                showPluginWelcome = true
            }
        }
        // The Scene Ripper gets the whole window: chapter chips, the frame
        // scrubber and the IAFD breakdown card all need real width.
        .sheet(isPresented: Binding(
            get: { viewModel.activeChapterSession != nil },
            set: { if !$0 { viewModel.activeChapterSession = nil } }
        )) {
            if let session = viewModel.activeChapterSession {
                // 80% of the SCREEN, as a floor. idealWidth alone kept losing
                // to the parent window — a sheet asked for its ideal size and
                // then got squeezed to whatever the app window happened to be,
                // so the chips wrapped in a pane half the display wide.
                // minWidth is the part AppKit won't argue with.
                let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1600, height: 1000)
                let wide = max(720, screen.width * 0.8)
                ChapterSelectorView(session: session)
                    .frame(minWidth: wide, idealWidth: wide, maxWidth: .infinity,
                           minHeight: 420, idealHeight: screen.height * 0.9, maxHeight: .infinity)
            }
        }
        .sheet(item: $vm.activeMetadataBrowser) { project in
            MetadataBrowserView(project: project)
        }
        // The breakdown, as something a person owns rather than something a
        // scraper last said.
        .sheet(item: $vm.activeBreakdownEditor) { project in
            SceneBreakdownEditorView(project: project)
        }
        // One scene, in full. A sheet for the same reason the Ripper is one:
        // a player plus cast plus facts does not fit the workspace rail.
        .sheet(item: $vm.activeSceneDetails) { target in
            SceneDetailsView(project: target.project, file: target.file, disc: target.disc)
        }
        // The favourites shelf: scenes from everywhere, no library around them.
        .sheet(isPresented: $vm.showingFavoriteScenes) {
            FavoriteScenesView()
        }
        .sheet(item: $vm.activePerformerPage) { person in
            PerformerPageView(person: person)
        }
        .sheet(item: $vm.pendingCoverChange) { change in
            CoverChangeSheet(change: change)
        }
        .sheet(isPresented: Binding(
            get: { !viewModel.sceneRenamePlans.isEmpty },
            set: { if !$0 { viewModel.sceneRenamePlans = [] } }
        )) {
            if let project = viewModel.selectedProject {
                SceneRenameSheet(project: project)
            }
        }
        .overlay {
            if !viewModel.lightboxImages.isEmpty {
                ImageLightbox()
            }
        }
        .overlay {
            if let preview = viewModel.previewFile {
                PreviewWindow(url: preview)
            }
        }
    }

    /// The preview rail right of the project pane. The Scene Ripper is NOT
    /// here any more — it opens as a popup, since 400 pt can't hold a row of
    /// 124 pt chapter chips.
    @ViewBuilder
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private var workspaceContent: some View {
        if let preview = viewModel.previewFile {
            VStack(spacing: 0) {
                PreviewPane(url: preview)
                Spacer(minLength: 0)
            }
        } else {
            ContentUnavailableView("Preview",
                                   systemImage: "play.rectangle.on.rectangle",
                                   description: Text("Click a file or a scanned title on the left."))
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if let session = viewModel.activeMarkerSession {
            // Scene marker editor — shown when a video file is opened for splitting
            SceneMarkerEditorView(session: session)
        } else if let project = viewModel.selectedProject {
            ProjectDetailView(project: project)
                .id(project.id)
        } else if case .job = viewModel.sidebarSelection, !viewModel.jobs.isEmpty {
            jobList
        } else if viewModel.jobs.isEmpty && viewModel.projects.isEmpty {
            DropZoneView()
        } else if !viewModel.jobs.isEmpty {
            jobList
        } else {
            ContentUnavailableView("Select a project",
                                   systemImage: "opticaldisc",
                                   description: Text("Pick a DVD project from the library sidebar."))
        }
    }

    private var jobList: some View {
        List(selection: Binding(
            get: { viewModel.selectedJob?.id },
            set: { id in viewModel.selectedJob = viewModel.jobs.first { $0.id == id } }
        )) {
            ForEach(viewModel.jobs) { job in
                JobRowView(job: job)
                    .tag(job.id)
                    .contextMenu {
                        jobContextMenu(for: job)
                    }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    @ViewBuilder
    private func jobContextMenu(for job: ConversionJob) -> some View {
        if job.isISO {
            Button("Reveal Source in Finder") {
                NSWorkspace.shared.selectFile(job.sourceURL.path, inFileViewerRootedAtPath: "")
            }
        }

        if job.status == .running {
            Button("Cancel") {
                viewModel.cancelJob(job)
            }
        }

        if job.status == .queued {
            Button("Remove from Queue") {
                viewModel.removeJob(job)
            }
        }

        if job.status == .completed || job.status == .failed || job.status == .cancelled {
            Button("Re-run") {
                Task { await viewModel.rerunJob(job) }
            }
        }

        Divider()

        // Removing a RUNNING job cancels it first — one mis-click in a context
        // menu throws away however long the rip has been reading the disc. Only
        // that case is worth a prompt; clearing a finished row is just tidying.
        Button(job.status == .running ? "Cancel and Remove…" : "Remove",
               role: .destructive) {
            if job.status == .running {
                jobPendingRemoval = job
            } else {
                viewModel.removeJob(job)
            }
        }
    }

    // (floatingCard lives below as a View extension)

}

// MARK: - Scene rename preview

/// Old → new for every exported scene file whose "Scene N" matched an IAFD
/// scene. Nothing moves until Rename is clicked, and rows can be unchecked.
private struct SceneRenameSheet: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let project: DVDProject

    var body: some View {
        @Bindable var vm = viewModel
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename Scenes from IAFD")
                .font(.title3.bold())
            Text("Matched by the scene number in each filename. Files without one (BTS, trailers) aren't listed.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($vm.sceneRenamePlans) { $plan in
                        HStack(alignment: .top, spacing: 8) {
                            Toggle("", isOn: $plan.enabled)
                                .labelsHidden()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(plan.currentName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .strikethrough(plan.enabled)
                                Text(plan.newName)
                                    .font(.caption.weight(.medium))
                            }
                            Spacer()
                            Text("Scene \(plan.sceneNumber)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { viewModel.sceneRenamePlans = [] }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                let count = viewModel.sceneRenamePlans.filter(\.enabled).count
                Button("Rename \(count) File\(count == 1 ? "" : "s")") {
                    viewModel.applySceneRenames(viewModel.sceneRenamePlans, for: project)
                }
                .buttonStyle(.borderedProminent)
                .disabled(count == 0)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 620, height: 440)
    }
}

// MARK: - Image lightbox

/// Full-viewport artwork viewer. Click the backdrop (or Esc) to close, arrow
/// keys / on-screen chevrons to page through the project's images. Drawn over
/// the whole window so covers aren't stuck inside the narrow project pane.
/// Full-resolution image viewer.
///
/// It opened fitted, and fitted was all it ever did — through a thumbnail
/// capped at 1400 px on the longest side. This library's contact sheets are
/// 1024 × 6214, so that cap rendered them 231 px wide and every caption on
/// them turned to grey mush. Nothing here downsamples now: `CoverThumbs.full`
/// decodes every pixel, and the two ways of looking at it are
///
///   fit    — the whole picture on screen, which is how it opens
///   width  — scaled until it spans the viewport left to right, letting a
///            tall picture run off the top and bottom
///
/// Click swaps between them. The wheel zooms freely from fit upwards and
/// dragging moves the picture around, both of which only mean anything once
/// the pixels are actually there.
private struct ImageLightbox: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @AppStorage("blurCovers") private var blurCovers = false
    @FocusState private var focused: Bool

    /// 1 = fitted. Everything else is a multiple of fitted size, so the maths
    /// stays the same whatever shape the picture is.
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panStart: CGSize = .zero
    /// Removed on disappear — while the lightbox is up it owns the wheel.
    @State private var wheelMonitor: Any?
    /// Decoded off the main actor. A 1024 × 6214 JPEG off the NAS is a read
    /// and a 25 MB decode, and nothing in a SwiftUI body may block — bodies
    /// re-run on every zoom step, so doing it inline would stall the drag as
    /// well as the open.
    @State private var image: NSImage?

    private static let maxZoom: CGFloat = 12

    var body: some View {
        let images = viewModel.lightboxImages
        let index = min(viewModel.lightboxIndex, max(0, images.count - 1))

        ZStack {
            Rectangle()
                .fill(.black.opacity(0.9))
                .ignoresSafeArea()
                .onTapGesture { close() }

            if images.indices.contains(index) {
                GeometryReader { geometry in
                    // 80 pt of margin at fit, so the picture never touches the
                    // window edge — but the viewport for FILL-WIDTH is the
                    // whole width, or "full left to right" would stop 80 pt
                    // short of it.
                    let viewport = CGSize(width: geometry.size.width - 80,
                                          height: geometry.size.height - 110)
                    picture(viewport: viewport, full: geometry.size)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                VStack {
                    Spacer()
                    caption(images: images, index: index)
                        .padding(.bottom, 16)
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            // SwiftUI has no scroll-wheel gesture. A local monitor is the
            // whole of the alternative — and swallowing the wheel is correct
            // here, since the lightbox covers everything that could scroll.
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                let step = 1 + max(-0.5, min(0.5, event.scrollingDeltaY * 0.01))
                zoom = max(1, min(Self.maxZoom, zoom * step))
                if zoom == 1 { pan = .zero }
                return nil
            }
        }
        .onDisappear {
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            wheelMonitor = nil
        }
        // A new picture starts fitted, or picture 2 inherits picture 1's zoom
        // and opens somewhere in the middle of itself.
        .onChange(of: index) { reset() }
        .task(id: images.indices.contains(index) ? images[index] : nil) {
            guard images.indices.contains(index) else { image = nil; return }
            let url = images[index]
            if let hit = CoverThumbs.fullCached(url) { image = hit; return }
            image = nil
            image = await Task.detached(priority: .userInitiated) {
                CoverThumbs.full(for: url)
            }.value
        }
        .onKeyPress(.leftArrow) { viewModel.stepLightbox(-1); return .handled }
        .onKeyPress(.rightArrow) { viewModel.stepLightbox(1); return .handled }
        .onKeyPress(.escape) { close(); return .handled }
        .onKeyPress(.space) {
            withAnimation(.easeInOut(duration: 0.28)) { reset() }
            return .handled
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private func picture(viewport: CGSize, full: CGSize) -> some View {
        if let image, image.size.width > 0 {
            let fitted = fit(image.size, in: viewport)
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: fitted.width, height: fitted.height)
                // 250 is a nominal, chosen so the shared rule lands on the
                // 40 pt radius this already used. The lightbox is the biggest
                // thing on screen; it needs the heaviest blur, and it must not
                // be the one image that opts out.
                .libraryBlur(width: 250)
                // contentShape BEFORE the transforms, so the hit area is the
                // picture and not the whole viewport — clicking the black
                // margin has to still close the lightbox.
                .contentShape(Rectangle())
                .onTapGesture {
                    // Fit ↔ full width. Anything the wheel did counts as
                    // "zoomed", so one click always gets you back to fitted.
                    // Animated, because the jump between the two is the whole
                    // width of the window and popping there tells you nothing
                    // about where you landed.
                    withAnimation(.easeInOut(duration: 0.28)) {
                        if zoom > 1 {
                            reset()
                        } else {
                            zoom = max(1, full.width / max(fitted.width, 1))
                            pan = .zero
                        }
                    }
                }
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            // × zoom. The gesture is attached INSIDE
                            // .scaleEffect, so its translation arrives in the
                            // picture's own unscaled space — a 100 pt drag at
                            // 4× reported 25 pt, and panning got slower the
                            // further in you went. `pan` is screen-space (see
                            // clamp, which bounds it by fitted × zoom), so the
                            // translation has to be brought into it.
                            pan = clamp(CGSize(width: panStart.width + value.translation.width * zoom,
                                               height: panStart.height + value.translation.height * zoom),
                                        fitted: fitted, viewport: full)
                        }
                        .onEnded { _ in panStart = pan }
                )
                .scaleEffect(zoom)
                .offset(pan)
                .frame(width: full.width, height: full.height)
        } else {
            ProgressView().controlSize(.large).tint(.white)
                .frame(width: full.width, height: full.height)
        }
    }

    private func caption(images: [URL], index: Int) -> some View {
        HStack(spacing: 12) {
            if images.count > 1 {
                Button { viewModel.stepLightbox(-1) } label: {
                    Image(systemName: "chevron.left.circle.fill").font(.title2)
                }
                .buttonStyle(.plain)
            }
            Text(images[index].lastPathComponent)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
            if zoom > 1 {
                Text("\(Int(zoom * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
            }
            if images.count > 1 {
                Text("\(index + 1) / \(images.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
                Button { viewModel.stepLightbox(1) } label: {
                    Image(systemName: "chevron.right.circle.fill").font(.title2)
                }
                .buttonStyle(.plain)
            }
            Divider().frame(height: 14).overlay(.white.opacity(0.3))
            Button { close() } label: {
                Image(systemName: "xmark.circle.fill").font(.title3)
            }
            .buttonStyle(.plain)
            .help("Close (Esc)")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(.black.opacity(0.55), in: Capsule())
    }

    /// Aspect-fit, which is what `contentMode: .fit` did before the size had
    /// to be known here to zoom relative to it.
    private func fit(_ size: CGSize, in viewport: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, viewport.width > 0, viewport.height > 0
        else { return size }
        let scale = min(viewport.width / size.width, viewport.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// Stop the picture being dragged off the screen entirely: pan is limited
    /// to whatever overflows the viewport, and pinned at centre on the axis
    /// that doesn't overflow.
    private func clamp(_ offset: CGSize, fitted: CGSize, viewport: CGSize) -> CGSize {
        let overflowX = max(0, (fitted.width * zoom - viewport.width) / 2)
        let overflowY = max(0, (fitted.height * zoom - viewport.height) / 2)
        return CGSize(width: min(overflowX, max(-overflowX, offset.width)),
                      height: min(overflowY, max(-overflowY, offset.height)))
    }

    private func reset() {
        zoom = 1
        pan = .zero
        panStart = .zero
    }

    private func close() {
        viewModel.lightboxImages = []
    }
}

// MARK: - Floating card style

extension View {
    /// iOS-style floating container: rounded, hairline border, soft shadow.
    func floatingCard() -> some View {
        self
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary, lineWidth: 1))
            .shadow(color: .black.opacity(0.16), radius: 9, y: 3)
    }
}


/// Old cover → new cover, with a yes/no. A metadata grab shouldn't quietly
/// swap artwork the user picked; this puts both on screen and asks.
struct CoverChangeSheet: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let change: ConversionViewModel.CoverChange

    var body: some View {
        VStack(spacing: 16) {
            Text("Replace the cover art?")
                .font(.title2.bold())
            Text(change.project.folderURL.lastPathComponent)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            ForEach(change.sides) { side in
                HStack(spacing: 14) {
                    labelled("On disk", url: side.current)
                    Image(systemName: "arrow.right")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    labelled("Downloaded", url: side.incoming)
                }
            }

            HStack {
                Button("Keep Mine") { viewModel.resolveCoverChange(change, accept: false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use the New One") { viewModel.resolveCoverChange(change, accept: true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 420)
    }

    private func labelled(_ caption: String, url: URL) -> some View {
        VStack(spacing: 5) {
            CoverThumbView(url: url, width: 120, height: 170)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(byteCount(url))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func byteCount(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}


/// A preview floating over the app, the way the cover lightbox does. It used
/// to live in a 400 pt rail that was empty most of the time and too narrow for
/// video when it wasn't — over the top it gets real size, and the DVD page
/// underneath keeps the full width.
struct PreviewWindow: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let url: URL

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { viewModel.previewFile = nil }
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(url.lastPathComponent)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button {
                        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("Reveal in Finder")
                    Button {
                        viewModel.previewFile = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                    .help("Close (Esc)")
                }
                .padding(12)
                Divider()
                PreviewPane(url: url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: 1100, maxHeight: 780)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.4), radius: 30, y: 12)
            .padding(40)
        }
        .transition(.opacity)
    }
}


/// Everything this Mac is doing or owes, down the right of the window: what's
/// ripping now, what's gathered to rip, and what's been ripped but still owes an
/// MP4. Rips stop at lossless MKV, so the backlog is a real state worth seeing.
/// The bot, and what it is actually doing — pinned to the bottom of the queue.
///
/// The queue above says WHAT is running; this says what is happening right now,
/// in the app's own words. They answer different questions, which is why the
/// log is here rather than folded into the job rows: a job that sits at 42% for
/// four minutes looks identical to a stuck one until you can see the lines
/// still arriving.
struct QueueActivityFooter: View {
    @Environment(ConversionViewModel.self) private var viewModel

    /// The tail is all anyone reads standing at the machine; the full history
    /// is the Activity panel's job (and the log file's). Keeping this bounded
    /// means the footer never becomes the expensive part of the sidebar.
    private static let visibleLines = 60

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            // Stacked, not side by side: at 300 pt of sidebar the bot and the
            // log were splitting one column between them and the log ended up
            // three words wide. Full width each is worth the vertical space.
            ConversionBotView(state: viewModel.currentBotState,
                              statusText: viewModel.activeJob?.currentStage.displayName)
                .frame(maxWidth: .infinity)
                .frame(height: 96)
            Divider()
            logLines
        }
        .background(.quaternary.opacity(0.25))
    }

    private var logLines: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(viewModel.logEntries.suffix(Self.visibleLines)) { entry in
                        Text(entry.message)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(colour(for: entry))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(entry.id)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
            }
            .frame(height: 150)
            // Follow the tail — the newest line is the one being read.
            .onChange(of: viewModel.logEntries.count) {
                guard let last = viewModel.logEntries.last else { return }
                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
            }
            .onAppear {
                if let last = viewModel.logEntries.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private func colour(for entry: LogEntry) -> Color {
        switch entry.level {
        case .error: .red
        case .warning: .orange
        default: .secondary
        }
    }
}

struct QueuePanel: View {
    @Environment(ConversionViewModel.self) private var viewModel
    /// Which queued titles have their scenes showing. Collapsed by default —
    /// a 12-scene disc would otherwise bury the encode backlog below it.
    @State private var openTitles: Set<UUID> = []

    var body: some View {
        let backlog = viewModel.mp4Backlog
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Queue")
                        .font(.headline)
                    Text("Ripping and encoding both run on this Mac")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                // Clears what hasn't started. The running job keeps its own
                // Cancel, because abandoning a rip mid-read is a heavier call
                // than emptying the list behind it.
                Button("Clear") { viewModel.clearQueue() }
                    .controlSize(.small)
                    .disabled(!viewModel.hasClearableQueue)
                    .help("Remove queued jobs and gathered rips. Anything already running keeps going.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // THIS MAC — ripping discs to lossless MKV. Without this
                    // there is no way to tell whether the machine is busy or
                    // whether anything is happening at all.
                    section("Working now", count: viewModel.jobs.filter { $0.status == .running || $0.status == .queued }.count)
                    let active = viewModel.jobs.filter { $0.status == .running || $0.status == .queued }
                    if active.isEmpty {
                        Text("Idle — nothing is ripping or encoding.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(active) { job in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: job.status == .running ? "record.circle" : "clock")
                                    .font(.caption)
                                    .foregroundStyle(job.status == .running ? Color.red : .secondary)
                                Text(job.displayName)
                                    .font(.callout)
                                    .lineLimit(1)
                            }
                            if job.status == .running {
                                ProgressView(value: job.progress)
                                    .controlSize(.small)
                                Text(job.currentMessage ?? job.currentStage.rawValue)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }

                    // Gathered but not started — the batch being assembled in
                    // Export Scenes. One row per title, opening onto the
                    // scene names, because "4 scenes" doesn't say WHICH four.
                    if !viewModel.exportQueue.isEmpty {
                        section("Queued to rip", count: viewModel.exportQueue.count)
                        ForEach(viewModel.exportQueue) { item in
                            QueuedTitleRow(item: item,
                                           isOpen: openTitles.contains(item.id),
                                           toggle: {
                                               if openTitles.contains(item.id) {
                                                   openTitles.remove(item.id)
                                               } else {
                                                   openTitles.insert(item.id)
                                               }
                                           },
                                           remove: { viewModel.removeFromExportQueue(item.id) })
                        }
                    }

                    Divider().padding(.vertical, 2)
                    section("Waiting on an encode", count: backlog.count)
                    if backlog.isEmpty {
                        Text("Nothing ripped is missing its MP4.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(backlog) { project in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(project.title)
                                    .font(.callout)
                                    .lineLimit(1)
                                Text("\(project.masterScenes.count) master\(project.masterScenes.count == 1 ? "" : "s")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button("Encode") { viewModel.encodeToMP4(project) }
                                .controlSize(.small)
                            // Take it off the list without encoding it. The
                            // masters stay; only the nagging stops.
                            Button {
                                viewModel.setEncodeDismissed(project, true)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Stop counting this as waiting. Nothing is deleted — the masters stay where they are.")
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(10)
            }

            if !backlog.isEmpty {
                Divider()
                VStack(spacing: 6) {
                    Button {
                        viewModel.encodeBacklog()
                    } label: {
                        Label("Encode All (\(backlog.reduce(0) { $0 + $1.masterScenes.count }))",
                              systemImage: "cpu")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Button("Dismiss All (\(backlog.count))") {
                        viewModel.dismissEncodeBacklog()
                    }
                    .controlSize(.small)
                    .help("Clear the backlog without encoding. Nothing is deleted.")
                }
                .padding(12)
            }

            QueueActivityFooter()
        }
        .background(.quaternary.opacity(0.15))
    }

    private func section(_ title: String, count: Int) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }
}

/// A queued title with its scenes one arrow away.
///
/// The names shown ARE the output filenames — `runChapterRip` appends only the
/// resolution suffix a post-rip probe measures. So this row is the last place
/// a wrong performer or an off-by-one scene number can be caught before a disc
/// gets read.
private struct QueuedTitleRow: View {
    let item: ConversionViewModel.ExportQueueItem
    let isOpen: Bool
    let toggle: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.projectTitle)
                        .font(.callout)
                        .lineLimit(1)
                    Text("Title \(item.titleIndex) · \(item.sceneCount) scene\(item.sceneCount == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { toggle() } }

            if isOpen {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(item.spec.groups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(group.baseName).mkv")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(chapterLabel(group.chapters))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, 16)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button("Remove from Queue", role: .destructive, action: remove)
        }
    }

    private func chapterLabel(_ range: ClosedRange<Int>) -> String {
        range.lowerBound == range.upperBound
            ? "Chapter \(range.lowerBound)"
            : "Chapters \(range.lowerBound)–\(range.upperBound)"
    }
}
