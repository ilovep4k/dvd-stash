import SwiftUI

// Settings as a macOS sidebar, not three crowded tabs.
//
// The General tab had NINE sections in a 500x420 window — output folder,
// behaviour, MP4 encoding, recycle bin, helper scripts, security, playback,
// metadata plugins, performance and cataloguing. Everything that didn't
// obviously belong to Encoding or Advanced landed there, so "General" had
// stopped meaning anything and the window was too small to show any of it.
//
// One page per topic, listed on the left. Adding a section now means asking
// which page it belongs to, which is a question with an answer — "is this
// general?" was not.
struct SettingsView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var settings = AppSettings.shared
    @State private var page: Page? = .general

    enum Page: String, CaseIterable, Identifiable {
        case general, encoding, performance, metadata, remote, security, recycleBin, advanced

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general:     return "General"
            case .encoding:    return "Encoding"
            case .performance: return "Performance"
            case .metadata:    return "Metadata"
            case .remote:      return "Remote"
            case .security:    return "Security"
            case .recycleBin:  return "Recycle Bin"
            case .advanced:    return "Advanced"
            }
        }

        var icon: String {
            switch self {
            case .general:     return "gearshape"
            case .encoding:    return "waveform"
            case .performance: return "speedometer"
            case .metadata:    return "text.magnifyingglass"
            case .remote:      return "antenna.radiowaves.left.and.right"
            case .security:    return "lock.shield"
            case .recycleBin:  return "trash"
            case .advanced:    return "slider.horizontal.3"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                ForEach(Page.allCases) { entry in
                    Label(entry.title, systemImage: entry.icon).tag(entry)
                }
            }
            .navigationSplitViewColumnWidth(min: 168, ideal: 184, max: 240)
        } detail: {
            Form {
                switch page ?? .general {
                case .general:     generalPage
                case .encoding:    encodingPage
                case .performance: performancePage
                case .metadata:    metadataPage
                case .remote:      remotePage
                case .security:    securityPage
                case .recycleBin:  recycleBinPage
                case .advanced:    advancedPage
                }
            }
            .formStyle(.grouped)
            .navigationTitle((page ?? .general).title)
        }
        // Resizable, with a floor that fits the widest page (the remote link
        // row) rather than the narrowest. The old fixed 500x420 clipped half
        // of General and could not be dragged bigger.
        .frame(minWidth: 780, idealWidth: 880, maxWidth: .infinity,
               minHeight: 520, idealHeight: 640, maxHeight: .infinity)
    }

    @State private var performerListMessage: String?
    @State private var copiedIP: String?

    private func importPreferred() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a preferred-performers list (one name per line)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let added = try PerformerStore.shared.importPreferred(from: url)
            performerListMessage = added == 0 ? "Already had them all" : "Added \(added)"
        } catch {
            performerListMessage = "Couldn't read that file"
        }
    }

    private func exportPreferred() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "preferred-performers.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PerformerStore.shared.exportPreferred(to: url)
            performerListMessage = "Exported \(PerformerStore.shared.preferredCount)"
        } catch {
            performerListMessage = "Couldn't write there"
        }
    }

    // MARK: - General

    @ViewBuilder
    private var generalPage: some View {
        // Named for what it actually does. Every library pipeline writes
        // into the project's own folder and never reads this — it is only
        // the landing spot for a video dropped in from outside the
        // library, which has no project folder to write beside. Labelling
        // it plain "Output" read as "this is where rips go", which has not
        // been true since the organize-dvd layout became the convention.
        Section {
            HStack {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(settings.outputDirectory.lastPathComponent)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Change...") {
                    showOutputPicker()
                }
            }
            .help(settings.outputDirectory.path)
        } header: {
            Text("Output for dropped files")
        } footer: {
            Text("Library rips ignore this — they land in the project's own "
                 + "folder (Scenes/, Source/MKV/, Screens/). This is only used "
                 + "for a video dropped in from outside the library.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section("Behavior") {
            Toggle("Auto-start when files are dropped", isOn: Bindable(settings).autoStartOnDrop)
            Toggle("Group collections in the library", isOn: Bindable(settings).groupCollections)
            Toggle("Clean up temporary files after conversion", isOn: Bindable(settings).cleanupTempFiles)
            Toggle("Show status bar", isOn: Bindable(settings).showStatusBar)
        }

        Section("Playback") {
            Toggle("Start previews muted", isOn: Bindable(settings).mutePreviews)
        }
    }

    // MARK: - Encoding

    @ViewBuilder
    private var encodingPage: some View {
        Section("Video Quality") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("CRF")
                    Spacer()
                    Text("\(settings.crfQuality)")
                        .monospacedDigit()
                    Text("— \(AppSettings.qualityLabel(for: settings.crfQuality))")
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: Binding(
                        get: { Double(settings.crfQuality) },
                        set: { settings.crfQuality = Int($0) }
                    ),
                    in: 0...51,
                    step: 1
                )

                HStack {
                    Text("Higher quality")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Smaller file")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Picker("Encoding speed", selection: Bindable(settings).encodingPreset) {
                ForEach(AppSettings.presets, id: \.self) { preset in
                    Text(preset.capitalized).tag(preset)
                }
            }
        }

        Section("Audio") {
            Picker("Bitrate", selection: Bindable(settings).audioBitrate) {
                ForEach(AppSettings.audioBitrates, id: \.self) { bitrate in
                    Text("\(bitrate) kbps").tag(bitrate)
                }
            }
        }

        Section("Deinterlacing") {
            Toggle("Enable deinterlacing", isOn: Bindable(settings).deinterlaceEnabled)

            if settings.deinterlaceEnabled {
                Toggle("Use QTGMC (VapourSynth)", isOn: Bindable(settings).useQTGMC)
                    .help("QTGMC produces superior 59.94fps output from interlaced DVD content.\nRequires VapourSynth + havsfunc installed on your system.")

                if settings.useQTGMC {
                    Picker("QTGMC preset", selection: Bindable(settings).qtgmcPreset) {
                        ForEach(AppSettings.qtgmcPresets, id: \.self) { preset in
                            Text(preset).tag(preset)
                        }
                    }
                    .help("Slow: Best quality (recommended)\nMedium: Balanced\nFast: Fastest")

                    Text("480i @ 29.97fps → 480p @ 59.94fps progressive")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Fallback filter", selection: Bindable(settings).deinterlaceFilter) {
                        ForEach(AppSettings.deinterlaceFilters, id: \.self) { filter in
                            Text(filter).tag(filter)
                        }
                    }
                    .help("bwdif: Bob-weighted deinterlacing (higher quality)\nyadif: Yet Another Deinterlacing Filter (faster)")
                }
                // Lives here rather than on Performance: it picks the
                // deinterlacer, and two pages that both configure
                // deinterlacing is how you end up with a setting nobody can
                // find.
                Toggle("Fast deinterlace (bwdif — ~10x faster than eedi2bob)",
                       isOn: Bindable(settings).fastDeinterlace)
            }
        }

        Section("MP4 Encoding") {
            Toggle("Encode to MP4 automatically after a rip",
                   isOn: Bindable(settings).autoEncodeMP4)
            Text("Rips stop at lossless MKV. The MP4 shelf copy is encoded here "
                 + "with your HandBrake preset — the slowest step, so it's opt-in.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Performance

    @ViewBuilder
    private var performancePage: some View {
        Section("Encoding Priority") {
            // No "Concurrent jobs" stepper: the queue runs one job at a
            // time on purpose, and the control that used to sit here wrote
            // a setting nothing read.
            Toggle("Low-priority encoding (keeps the machine responsive)",
                   isOn: Bindable(settings).lowPriorityEncoding)
            Text("Runs HandBrake at nice -n 15 with utility QoS, so interactive "
                 + "work keeps the fast cores. Encoding still uses every idle one.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }

        Section("Cataloguing (after each rip)") {
            Toggle("Contact sheet per title & scene", isOn: Bindable(settings).catalogueContactSheets)
            Toggle("Split scenes at chapter fades", isOn: Bindable(settings).catalogueScenes)
            Toggle("Extract photos from slideshow titles", isOn: Bindable(settings).cataloguePhotos)
            Toggle("Save menu screenshots", isOn: Bindable(settings).catalogueMenus)
            Toggle("Save menu as video clip", isOn: Bindable(settings).catalogueMenuVideo)
            Stepper("Menu clip length: \(settings.catalogueMenuSeconds)s",
                    value: Bindable(settings).catalogueMenuSeconds, in: 4...30)
        }
    }

    // MARK: - Metadata

    @ViewBuilder
    private var metadataPage: some View {
        Section("Metadata Plugins") {
            PluginManagerView()
            Divider()
            Toggle("Fetch metadata through a persistent browser session",
                   isOn: Bindable(settings).browserFetch)
                .help("Keeps one hidden browser alive with stored cookies so lookups don't look like a bot — avoids Cloudflare 403s")
            ScraperSessionRow()
            // Site quirks worth writing down, because each one cost a
            // failed lookup to find and looks like a bug until you know.
            VStack(alignment: .leading, spacing: 3) {
                Text("What the app knows about the credits search")
                    .font(.caption.weight(.medium))
                Text("• Commas are removed from the search, not escaped — "
                     + "\"Games, Gags, and Giggles\" returns nothing; without them it finds the film.")
                Text("• Results are drawn by DataTables after the page loads, so a lookup "
                     + "waits for the table rather than reading the empty shell.")
                Text("• No results table at all means the title genuinely isn't listed; "
                     + "a page that never finishes means the session needs a person.")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            DiscFeatureReport()
        }

        Section("Preferred Performers") {
            Text("\(PerformerStore.shared.preferredCount) name\(PerformerStore.shared.preferredCount == 1 ? "" : "s") lead cast lists and filename suggestions.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Import…") { importPreferred() }
                Button("Export…") { exportPreferred() }
                if let performerListMessage {
                    Text(performerListMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Kept with the library, not in the repo — it's your list of real "
                 + "names. Import merges and never demotes anyone.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }

        Section("Stash Integration") {
            TextField("Stash server URL", text: Bindable(settings).stashURL,
                      prompt: Text("http://10.0.0.114:9998"))
                .textFieldStyle(.roundedBorder)
            SecureField("API key", text: Bindable(settings).stashAPIKey,
                        prompt: Text("Your Stash JWT token"))
                .textFieldStyle(.roundedBorder)
            StashTestAndSyncRow()
            Text("Read-only: fetches performer names, aliases, and headshots to resolve cast "
                 + "against your library. Uses aliases to match names like 'Jane Doe' to "
                 + "Stash's 'Jayne Doe'. Gender and headshots are only added when missing. "
                 + "The key is stored in the vault, never in preferences.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Remote

    @ViewBuilder
    private var remotePage: some View {
        Section("Remote Library (any browser, or the iOS app)") {
            Toggle("Serve this library on the local network",
                   isOn: Bindable(settings).remoteAccessEnabled)
                .onChange(of: settings.remoteAccessEnabled) { _, on in
                    if on {
                        LibraryServer.shared.start(port: UInt16(settings.remoteAccessPort),
                                                   viewModel: viewModel)
                    } else {
                        LibraryServer.shared.stop()
                    }
                }
            if settings.remoteAccessEnabled {
                Toggle("Let viewers start work on this Mac",
                       isOn: Bindable(settings).remoteControlEnabled)
                    .help("Organize, metadata lookups and queue control. "
                          + "Off makes the server read-only: nothing on the network can change a byte.")
                // One link with the token already in it. Clicking opens the
                // web viewer here; copying is the entire setup on any other
                // device. Nobody should have to assemble an IP, a port and a
                // 32-character token by hand — that was the old UI, and it
                // is the step where this stops being worth using.
                ForEach(LibraryServer.lanHints(), id: \.self) { ip in
                    let link = "http://\(ip):\(settings.remoteAccessPort)/?token=\(settings.remoteAccessToken)"
                    HStack(spacing: 8) {
                        if let url = URL(string: link) {
                            Link(destination: url) {
                                Text(link).lineLimit(1).truncationMode(.middle)
                            }
                        } else {
                            Text(link).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        Button(copiedIP == ip ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(link, forType: .string)
                            copiedIP = ip
                        }
                        .controlSize(.small)
                    }
                    .font(.caption)
                    .help(link)
                }
                Button("New token") {
                    settings.remoteAccessToken = AppSettings.freshToken()
                    copiedIP = nil
                    LibraryServer.shared.start(port: UInt16(settings.remoteAccessPort),
                                               viewModel: viewModel)
                }
                .controlSize(.small)
            }
            Text("Read-only: the viewer can list and play, never rip or organize. "
                 + "The link carries the token, so treat it like a password — "
                 + "anything on your network holding it can read the whole library. "
                 + "\"New token\" invalidates every link already handed out.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Security

    @ViewBuilder
    private var securityPage: some View {
        Section("Vault") {
            VaultRow()
        }

        Section("Lock") {
            ChangePINRow()
            Toggle("Hide the library after a minute of no activity",
                   isOn: Bindable(settings).autoHideWhenIdle)
                .help("Blurs the window when you stop touching it. One click anywhere brings it back — no PIN. Use ⌘⇧L to actually lock.")
        }

        Section("Privacy") {
            // Was filed under "Behavior", which is where a privacy control
            // goes to be forgotten.
            Toggle("Blur cover art", isOn: Bindable(settings).blurCovers)
            Text("Covers are blurred beyond recognition in the sidebar, grid and "
                 + "detail header. The files themselves are untouched.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Recycle Bin

    @ViewBuilder
    private var recycleBinPage: some View {
        Section("Masters") {
            Toggle("Bin the master once its MP4 exists",
                   isOn: Bindable(settings).autoBinMasters)
            Text("A move, not a delete: masters go to .recycle inside the library "
                 + "(same volume, so it's instant), stay \(RecycleBin.purgeAfterDays) days, "
                 + "and can be restored with one click. A master is never binned while "
                 + "its MP4 is missing.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }

        Section("Contents") {
            RecycleBinRow()
        }
    }

    // MARK: - Advanced

    @ViewBuilder
    private var advancedPage: some View {
        Section("Scene Detection") {
            Toggle("Enable scene detection", isOn: Bindable(settings).sceneDetectionEnabled)
                .help("Split titles into scenes at black frame boundaries")
        }

        Section("Title Roles") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Call a title Junk under")
                    Spacer()
                    Text("\(settings.minTitleDuration)s")
                        .monospacedDigit()
                }

                Slider(
                    value: Binding(
                        get: { Double(settings.minTitleDuration) },
                        set: { settings.minTitleDuration = Int($0) }
                    ),
                    in: 10...300,
                    step: 10
                )

                Text("A suggestion, not a filter: shorter titles are proposed as Junk "
                     + "and shown that way in the disc's title list, where you can "
                     + "disagree. Ripping covers everything not marked Junk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section("Content") {
            Toggle("Keep DVD menu video", isOn: Bindable(settings).keepMenuVideo)
            Toggle("Extract subtitle tracks", isOn: Bindable(settings).extractSubtitles)
            Toggle("Keep disc image files (photos)", isOn: Bindable(settings).keepDiscImages)
        }

        Section("Helper Scripts") {
            TextField("Tools folder", text: Bindable(settings).toolsDirectory,
                      prompt: Text("a dvd-to-mp4 checkout (optional)"))
                .textFieldStyle(.roundedBorder)
            Text("Where organize-dvd.zsh, metadata-scraper.py and scrapers/ live. "
                 + "Only needed when the app doesn't sit inside the repo.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }

        // The API-key field that lived here is gone. Metadata comes from
        // the scraper definitions in scrapers/ — no model call, no key, and
        // nothing to leave a credential sitting in UserDefaults for.
    }

    // MARK: - Helpers

    private func showOutputPicker() {
        let panel = NSOpenPanel()
        panel.title = "Choose Output Directory"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            settings.outputDirectory = url
        }
    }
}

/// Change the 4-digit PIN. Requires the current one — losing it means
/// deleting the Keychain item (there's no recovery by design).
private struct ChangePINRow: View {
    @State private var current = ""
    @State private var new = ""
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField("Current PIN", text: $current)
                    .frame(width: 110)
                SecureField("New PIN", text: $new)
                    .frame(width: 110)
                Button("Change PIN") {
                    if AppLock.shared.changePIN(current: current, new: new) {
                        status = "PIN changed."
                    } else {
                        status = "Wrong current PIN, or the new one isn't 4 digits."
                    }
                    current = ""
                    new = ""
                }
                .disabled(!AppLock.isValid(current) || !AppLock.isValid(new))
            }
            if let status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(status.hasPrefix("PIN changed") ? Color.secondary : Color.red)
            }
        }
    }
}

/// What's in the bin, and the two things you can do about it.
///
/// Restore is per-file because the reason you come here is usually one bad
/// encode, not a change of heart about everything. Empty is the only button in
/// the app that destroys data, so it says exactly how much before it does.
private struct RecycleBinRow: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var entries: [RecycleBin.Entry] = []
    @State private var confirmEmpty = false

    private var roots: [URL] { AppSettings.shared.libraryRoots }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entries.isEmpty {
                Text("The bin is empty.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let bytes = entries.reduce(0) { $0 + $1.bytes }
                HStack {
                    Text("\(entries.count) file(s) — "
                         + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                        .font(.caption)
                    Spacer()
                    Button("Empty…") { confirmEmpty = true }
                        .controlSize(.small)
                }
                ForEach(entries.prefix(8)) { entry in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.displayName).font(.caption).lineLimit(1)
                            Text("\(entry.projectName) · \(entry.daysLeft) day(s) left")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button("Restore") { restore(entry) }
                            .controlSize(.small)
                    }
                }
                if entries.count > 8 {
                    Text("+ \(entries.count - 8) more").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .task { reload() }
        .confirmationDialog("Delete everything in the bin?",
                            isPresented: $confirmEmpty, titleVisibility: .visible) {
            Button("Delete Permanently", role: .destructive) {
                for root in roots {
                    let (count, bytes) = RecycleBin.empty(libraryRoot: root)
                    if count > 0 {
                        viewModel.log("Recycle: emptied \(count) file(s) — "
                            + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                    }
                }
                reload()
            }
            Button("Keep", role: .cancel) { }
        } message: {
            let bytes = entries.reduce(0) { $0 + $1.bytes }
            Text("\(entries.count) file(s), "
                 + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                 + ". This cannot be undone.")
        }
    }

    private func reload() {
        entries = roots.flatMap { RecycleBin.entries(in: $0) }
            .sorted { $0.binnedAt > $1.binnedAt }
    }

    private func restore(_ entry: RecycleBin.Entry) {
        guard let root = roots.first(where: { entry.originalPath.hasPrefix($0.path) }) ?? roots.first
        else { return }
        if let problem = RecycleBin.restore(entry, libraryRoot: root) {
            viewModel.log("Recycle: \(problem)", level: .warning)
        } else {
            viewModel.log("Recycle: restored \(entry.displayName)")
            if let project = viewModel.projects.first(where: {
                entry.projectFolder == $0.folderURL.path
            }) {
                viewModel.refreshProject(project)
            }
        }
        reload()
    }
}

/// Whether the scraper session can currently reach IAFD — asked once, shown
/// plainly. A session that needs a person is worth knowing BEFORE starting a
/// batch, not 40 projects in when every lookup has quietly come back empty.
private struct ScraperSessionRow: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var state: BrowserSession.Readiness = .unknown
    @State private var checking = false

    var body: some View {
        HStack(spacing: 8) {
            switch state {
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                Text("Session not checked yet").font(.caption)
            case .ready:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Session is working").font(.caption)
            case .challenged(let why):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(why).font(.caption).lineLimit(2)
            }
            Spacer()
            Button(checking ? "Checking…" : "Check") {
                checking = true
                Task {
                    state = await BrowserSession.shared.checkReadiness(force: true)
                    checking = false
                    viewModel.log("Browser session: \(state == .ready ? "working" : "needs a person")")
                }
            }
            .controlSize(.small)
            .disabled(checking)
        }
        .task { state = await BrowserSession.shared.readiness }
    }
}

/// Test Stash connection and sync performers.
private struct StashTestAndSyncRow: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var settings = AppSettings.shared
    @State private var state: StashSessionState = .unchecked
    @State private var testing = false
    @State private var syncing = false

    enum StashSessionState {
        case unchecked
        case testing
        case ready(String)  // count of performers
        case failed(String) // error message
        case synced(Int)    // number resolved
    }

    var body: some View {
        HStack(spacing: 8) {
            switch state {
            case .unchecked:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                Text("Not tested").font(.caption)
            case .testing:
                ProgressView().scaleEffect(0.8)
                Text("Testing…").font(.caption)
            case .ready(let count):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(count).font(.caption)
            case .failed(let why):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(why).font(.caption).lineLimit(2)
            case .synced(let count):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Synced \(count) performer\(count == 1 ? "" : "s")").font(.caption)
            }
            Spacer()
            Button(testing ? "Testing…" : "Test Connection") {
                testConnection()
            }
            .controlSize(.small)
            .disabled(testing || syncing || settings.stashURL.trimmingCharacters(in: .whitespaces).isEmpty
                      || settings.stashAPIKey.trimmingCharacters(in: .whitespaces).isEmpty)
            Button(syncing ? "Syncing…" : "Sync Performers") {
                syncPerformers()
            }
            .controlSize(.small)
            .disabled(syncing || testing || settings.stashURL.trimmingCharacters(in: .whitespaces).isEmpty
                      || settings.stashAPIKey.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func testConnection() {
        testing = true
        state = .testing
        Task {
            defer { testing = false }
            guard let url = URL(string: settings.stashURL) else {
                state = .failed("Invalid URL")
                return
            }
            let client = StashClient(baseURL: url, apiKey: settings.stashAPIKey)
            do {
                let result = try await client.testConnection()
                state = .ready(result)
                viewModel.log("Stash: \(result)")
            } catch let error as StashError {
                state = .failed(error.errorDescription ?? "Unknown error")
                viewModel.log("Stash: \(error.errorDescription ?? "Failed")", level: .warning)
            } catch {
                state = .failed("Network error")
                viewModel.log("Stash: \(error.localizedDescription)", level: .warning)
            }
        }
    }

    private func syncPerformers() {
        syncing = true
        Task {
            defer { syncing = false }
            guard let url = URL(string: settings.stashURL) else {
                state = .failed("Invalid URL")
                return
            }
            let client = StashClient(baseURL: url, apiKey: settings.stashAPIKey)
            do {
                let resolved = try await PerformerStore.shared.syncFromStash(client: client, baseURL: url)
                state = .synced(resolved)
                viewModel.log("Stash: synced \(resolved) performer\(resolved == 1 ? "" : "s")")
            } catch let error as StashError {
                state = .failed(error.errorDescription ?? "Unknown error")
                viewModel.log("Stash: \(error.errorDescription ?? "Failed")", level: .warning)
            } catch {
                state = .failed("Sync failed")
                viewModel.log("Stash: \(error.localizedDescription)", level: .warning)
            }
        }
    }
}
