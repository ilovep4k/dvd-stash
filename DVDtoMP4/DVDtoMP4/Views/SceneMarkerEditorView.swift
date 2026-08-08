import SwiftUI

// SceneMarkerEditorView: The main view for manual scene marking and splitting.
//
// This replaces the automatic scene detection flow for video files. Instead of
// relying on blackdetect/silencedetect (which doesn't work reliably for this
// content type), the user manually scrubs through the video and places markers
// at scene boundaries.
//
// Layout:
// ┌──────────────────────────────────────────┐
// │  [Metadata: Title (Year)]   [IAFD URL]   │
// │  ┌──────────────────────────────────────┐│
// │  │          VIDEO PLAYER                ││
// │  └──────────────────────────────────────┘│
// │  ┌──────────────────────────────────────┐│
// │  │ ▼ Intro  ▼ Scene 1   ▼ Scene 2      ││
// │  │ ══════════════════════════════ ▌red   ││
// │  └──────────────────────────────────────┘│
// │  [<<] [Play] [>>] [Add Marker] [Split]   │
// │  Scene List with performers + times       │
// └──────────────────────────────────────────┘

struct SceneMarkerEditorView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let session: SceneMarkerSession

    // Opt-in, not forced. This opened the lookup sheet on top of the editor
    // every single time, so marking scenes always began with dismissing a modal
    // — and saved project metadata already auto-loads on open, so the sheet is
    // only ever needed when the automatic load found nothing.
    @State private var showCreditsSheet = false
    @State private var metadataSaveMessage: String?
    @State private var creditsURLString = ""
    @State private var searchQuery = ""
    @State private var searchResults: [ScraperSearchResult] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var isPlaying = false
    @State private var seekTo: Double?
    @State private var playerReady = false

    var body: some View {
        VStack(spacing: 0) {
            // Metadata header (shown when IAFD data is loaded)
            if let meta = session.metadata {
                HStack {
                    Text("\(meta.title) (\(meta.year))")
                        .font(.headline)
                    if let studio = meta.studio, !studio.isEmpty {
                        Text("· \(studio)")
                            .foregroundStyle(.secondary)
                    }
                    Text("— \(meta.scenes.count) scenes")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Close Editor") {
                        viewModel.activeMarkerSession = nil
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                Divider()
            } else {
                HStack {
                    Text(session.videoURL.lastPathComponent)
                        .font(.headline)
                    Spacer()
                    Button("Close Editor") {
                        viewModel.activeMarkerSession = nil
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                Divider()
            }

            // Video player — uses VLCKit for native MKV/Matroska support
            // without needing to remux to a temp MP4 (which would double disk usage)
            VideoFilePlayerView(
                url: session.videoURL,
                onTimeUpdate: { time in
                    session.currentTime = time
                },
                onDurationReady: { duration in
                    session.duration = duration
                },
                seekTo: $seekTo,
                isPlaying: $isPlaying
            )
            .frame(minHeight: 300, idealHeight: 400)

            Divider()

            // Marker timeline
            MarkerTimelineView(session: session) { time in
                seek(to: time)
            }
            .frame(height: 80)
            .padding(.horizontal)

            Divider()

            // Transport controls + marker buttons
            HStack(spacing: 12) {
                Button(action: { seekRelative(-5) }) {
                    Image(systemName: "gobackward.5")
                }

                Button(action: togglePlayPause) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 20)
                }

                Button(action: { seekRelative(5) }) {
                    Image(systemName: "goforward.5")
                }

                Divider().frame(height: 20)

                // Time display
                Text(formatTime(session.currentTime))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("/")
                    .foregroundStyle(.tertiary)
                Text(formatTime(session.duration))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Spacer()

                // Marker buttons
                Button("Intro") {
                    let marker = SceneMarker(timestamp: session.currentTime, type: .intro, label: "Intro")
                    session.markers.append(marker)
                }
                .help("Mark current position as the start of the intro")

                Button("Add Scene (M)") {
                    session.addMarker(at: session.currentTime)
                }
                .keyboardShortcut("m")
                .help("Mark current position as the start of a new scene")

                Button("Outro") {
                    let marker = SceneMarker(timestamp: session.currentTime, type: .outro, label: "Outro")
                    session.markers.append(marker)
                }
                .help("Mark current position as the start of the outro")

                Divider().frame(height: 20)

                Button("Credits Lookup") {
                    showCreditsSheet = true
                }

                // Split button — the main action
                Button(action: splitVideo) {
                    if session.isSplitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Split", systemImage: "scissors")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.markers.isEmpty || session.isSplitting)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            // Split progress
            if session.isSplitting, let message = session.splitMessage {
                HStack {
                    ProgressView(value: session.splitProgress)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.bottom, 4)
            }

            Divider()

            // Scene list — shows all markers with their time ranges and performers
            sceneList
                .frame(minHeight: 100, maxHeight: 200)
        }
        .onAppear {
            probeVideoMetadata()
            if searchQuery.isEmpty { searchQuery = defaultSearchQuery() }
        }
        .sheet(isPresented: $showCreditsSheet) {
            creditsSheet
        }
    }

    // MARK: - Scene List

    private var sceneList: some View {
        Group {
            if session.markers.isEmpty {
                VStack {
                    Spacer()
                    Text("No markers yet — scrub the video and click \"Add Scene\" to mark scene boundaries")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                    Spacer()
                }
            } else {
                List {
                    ForEach(Array(session.segments.enumerated()), id: \.element.marker.id) { idx, segment in
                        HStack {
                            // Joined indicator — this segment merges into the one above
                            if segment.marker.joinedWithPrevious {
                                Image(systemName: "arrow.turn.down.right")
                                    .foregroundStyle(.tertiary)
                            }

                            // Merge with previous — group chapters into one exported clip
                            Button {
                                segment.marker.joinedWithPrevious.toggle()
                            } label: {
                                Image(systemName: segment.marker.joinedWithPrevious ? "arrow.up.circle.fill" : "arrow.up.circle")
                            }
                            .buttonStyle(.plain)
                            .disabled(idx == 0)
                            .help("Join with previous segment (export as one clip)")

                            // Type badge with color
                            Text(segment.marker.type.displayName)
                                .font(.caption)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(badgeColor(for: segment.marker.type).opacity(0.2))
                                .cornerRadius(4)

                            // Label + performer
                            VStack(alignment: .leading, spacing: 2) {
                                Text(segment.marker.label)
                                    .fontWeight(.medium)
                                if let performer = segment.marker.performer {
                                    Text(performer)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            // Output filename preview
                            Text(session.filename(for: segment.marker, extension: "mp4"))
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)

                            // Time range
                            Text("\(formatTime(segment.start)) → \(formatTime(segment.end))")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)

                            // Seek to this marker
                            Button {
                                seek(to: segment.start)
                            } label: {
                                Image(systemName: "play.circle")
                            }
                            .buttonStyle(.plain)
                            .help("Seek to this marker")

                            // Delete button
                            Button(role: .destructive) {
                                session.removeMarker(segment.marker)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    // MARK: - IAFD Sheet

    /// Opt-in sheet for looking a title up on a metadata source. The page is
    /// parsed by the installed scraper definition — title, year and the
    /// per-scene performers — with no model call involved.
    private var creditsSheet: some View {
        VStack(spacing: 16) {
            Text("Credits Lookup")
                .font(.headline)

            Text("Search the credits site by title or paste a movie URL to auto-populate scene info and performer names.\nThis is optional — you can skip and name scenes manually.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            // Search by title
            HStack {
                TextField("Movie title", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { searchIAFD() }
                Button("Search") {
                    searchIAFD()
                }
                .disabled(searchQuery.isEmpty || isSearching)
            }
            .frame(width: 450)

            if isSearching {
                ProgressView("Searching…")
            }

            if let searchError {
                Text(searchError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .frame(width: 450)
            }

            if !searchResults.isEmpty {
                List(searchResults) { result in
                    Button {
                        creditsURLString = result.url
                        fetchCredits()
                    } label: {
                        HStack {
                            Text(result.title)
                                .fontWeight(.medium)
                            if let year = result.year {
                                Text("(\(String(year)))")
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(width: 450, height: 150)
            }

            Divider().frame(width: 450)

            TextField("Paste the movie page URL…", text: $creditsURLString)
                .textFieldStyle(.roundedBorder)
                .frame(width: 450)

            if session.isLoadingMetadata {
                ProgressView("Fetching metadata...")
            }

            if let error = session.metadataError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .frame(width: 450)
            }

            if let meta = session.metadata {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(meta.title) (\(meta.year))")
                        .fontWeight(.medium)
                    if let studio = meta.studio, !studio.isEmpty {
                        Text(studio)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("\(meta.scenes.count) scene(s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(meta.scenes, id: \.number) { scene in
                        Text("Scene \(scene.number): \(scene.femalePerformer)")
                            .font(.caption)
                    }
                }
                .padding()
                .background(.secondary.opacity(0.1))
                .cornerRadius(8)
            }

            HStack(spacing: 12) {
                Button("Skip") {
                    showCreditsSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Fetch") {
                    fetchCredits()
                }
                .buttonStyle(.borderedProminent)
                .disabled(creditsURLString.isEmpty || session.isLoadingMetadata)
                .keyboardShortcut(.defaultAction)

                if session.metadata != nil {
                    Button("Save to Project") {
                        saveMetadataToProject()
                    }
                    .buttonStyle(.bordered)
                    .help("Write metadata.md into the project folder so this lookup persists")

                    Button("Done") {
                        showCreditsSheet = false
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let message = metadataSaveMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(minWidth: 520)
    }

    private func saveMetadataToProject() {
        guard let meta = session.metadata else { return }
        let folder = ProjectMetadataService.projectFolder(forVideo: session.videoURL)
        do {
            let file = try ProjectMetadataService.saveCredits(
                meta,
                sourceURL: creditsURLString.isEmpty ? nil : creditsURLString,
                projectFolder: folder
            )
            metadataSaveMessage = "Saved \(file.lastPathComponent) in \(folder.lastPathComponent)"
        } catch {
            metadataSaveMessage = error.localizedDescription
        }
    }

    // MARK: - Video Metadata

    /// Probe the video with ffprobe on appear to get framerate and resolution for filenames.
    /// Duration is provided by VLCKit via the onDurationReady callback.
    private func probeVideoMetadata() {
        Task {
            let ffmpeg: FFmpegService
            do {
                ffmpeg = try FFmpegService()
            } catch {
                ffmpeg = FFmpegService(ffmpegPath: "/opt/homebrew/bin/ffmpeg", ffprobePath: "/opt/homebrew/bin/ffprobe")
            }

            do {
                let probe = try await ffmpeg.probe(file: session.videoURL)
                if let videoStream = probe.streams?.first(where: { $0.codecType == "video" }) {
                    await MainActor.run {
                        if let height = videoStream.height {
                            session.resolution = "\(height)p"
                        }
                        if let rateStr = videoStream.rFrameRate {
                            session.framerate = "\(parseFPS(rateStr))fps"
                        }
                    }
                }
            } catch {
                // Non-critical — defaults (30fps, 480p) are fine
            }

            // Seed markers from embedded chapters (MP4s ripped by HandBrake carry
            // the DVD's chapter track). Each chapter becomes a marker; delete
            // markers to merge chapters into one export range.
            if let chapters = try? await ffmpeg.probeChapters(file: session.videoURL), !chapters.isEmpty {
                await MainActor.run {
                    session.seedFromChapters(chapters)
                }
            }
        }
    }

    private func parseFPS(_ rateString: String) -> Int {
        let parts = rateString.split(separator: "/")
        guard parts.count == 2,
              let num = Double(parts[0]),
              let den = Double(parts[1]),
              den > 0 else {
            return 30
        }
        return Int((num / den).rounded())
    }

    // MARK: - Playback Controls

    /// VideoFilePlayerView is controlled via bindings — toggle isPlaying and set seekTo
    private func togglePlayPause() {
        isPlaying.toggle()
    }

    private func seek(to time: Double) {
        seekTo = time
        session.currentTime = time
    }

    private func seekRelative(_ offset: Double) {
        let newTime = max(0, min(session.duration, session.currentTime + offset))
        seek(to: newTime)
    }

    // MARK: - IAFD

    /// Search field prefilled from the PROJECT FOLDER name when the video
    /// lives in a library project (the folder is the canonical title; the
    /// video filename carries scene/fps suffixes that pollute IAFD search).
    /// Falls back to the filename for videos outside the library, stripped of
    /// extension and common resolution/fps/source junk tokens.
    private func defaultSearchQuery() -> String {
        let parent = session.videoURL.deletingLastPathComponent()
        var base = ["scenes", "exported"].contains(parent.lastPathComponent.lowercased())
            ? parent.deletingLastPathComponent().lastPathComponent
            : session.videoURL.deletingPathExtension().lastPathComponent
        // Library convention: "Title - Performer(s) - tags". Keep only the title —
        // performer names and tags pollute IAFD's comprehensive search.
        if let sep = base.range(of: " - ") { base = String(base[..<sep.lowerBound]) }
        // Drop bracketed qualifiers: (Disc 2), [DVD9], (2004)…
        base = base
            .replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
        let junk: Set<String> = [
            "1080p", "720p", "480p", "2160p", "4k", "x264", "x265",
            "h264", "h265", "hevc", "60fps", "30fps", "web", "webrip",
            "bluray", "brrip", "dvdrip", "hdrip", "xvid", "aac",
            "disc", "dvd5", "dvd9", "copy", "bts", "title",
        ]
        let tokens = base.split(whereSeparator: { $0 == " " || $0 == "-" })
            .filter { !junk.contains($0.lowercased()) }
        return tokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    private func searchIAFD() {
        isSearching = true
        searchError = nil
        searchResults = []
        let query = searchQuery

        Task {
            do {
                let service = MetadataFetcher()
                let results = try await service.search(title: query)
                await MainActor.run {
                    searchResults = results
                    isSearching = false
                }
            } catch {
                await MainActor.run {
                    searchError = error.localizedDescription
                    isSearching = false
                }
            }
        }
    }

    private func fetchCredits() {
        guard let url = URL(string: creditsURLString) else {
            session.metadataError = "Invalid URL"
            return
        }

        session.isLoadingMetadata = true
        session.metadataError = nil

        Task {
            do {
                let service = MetadataFetcher()
                let metadata = try await service.fetchMetadata(from: url)
                await MainActor.run {
                    session.applyMetadata(metadata)
                    session.isLoadingMetadata = false
                }
            } catch {
                await MainActor.run {
                    session.metadataError = error.localizedDescription
                    session.isLoadingMetadata = false
                }
            }
        }
    }

    // MARK: - Split

    private func splitVideo() {
        guard !session.markers.isEmpty else { return }
        Task {
            await viewModel.splitWithMarkers(session: session)
        }
    }

    // MARK: - Helpers

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return "\(mins):\(String(format: "%02d", secs))"
    }

    private func badgeColor(for type: MarkerType) -> Color {
        switch type {
        case .intro: .blue
        case .scene: .green
        case .outro: .orange
        }
    }
}
