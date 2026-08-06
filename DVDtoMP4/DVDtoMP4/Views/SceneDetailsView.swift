import SwiftUI
import AVFoundation

// One scene, in full: what it is, who is in it, and what state it's in.
//
// The Scene Ripper DEFINES scenes; this VIEWS one. It opens as a sheet for the
// same reason the Ripper does — a player plus a cast list plus the facts does
// not fit the 400 pt workspace rail.
//
// Everything here is a judgement about content rather than about files, so it
// is saved into the project's own Metadata/scenes.json as it is made. There is
// no Save button, for the same reason the Ripper doesn't have one.
struct SceneDetailsView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    let project: DVDProject
    /// nil while the scene is still only chapter marks on the disc.
    let file: URL?
    /// How to play it off the disc. The scene is watchable either way — that
    /// is the whole reason this opens for an unripped scene at all.
    var disc: ConversionViewModel.SceneDetailsTarget.DiscScene?

    @State private var record: SceneRecord?
    @State private var facts: SceneFacts?
    /// The crop being edited, so the overlay follows a stepper immediately
    /// rather than after the round trip through scenes.json.
    @State private var draftCrop: SceneCrop?
    @State private var detectingCrop = false
    @State private var cropNote: String?
    /// Crop is a rare, deliberate job. Four steppers sat open under every
    /// scene reading like part of the file's description.
    @State private var showCrop = false
    /// nil = "whatever is most finished", so an encode landing mid-session
    /// promotes the player without the user having chosen the old one.
    @State private var source: SceneSource?
    @State private var stillImages: [NSImage?] = []
    @State private var generatingStills = false

    private var meta: MovieMetadata? { ProjectMetadataService.read(projectFolder: project.folderURL) }
    private var sceneNumber: Int? {
        file.flatMap { SceneRename.sceneNumber(from: $0.lastPathComponent) }
    }
    /// Nothing cut yet — the disc is the only copy.
    private var onDiscOnly: Bool { file == nil }

    /// The MP4 shelf copy of this scene, when it exists. A master with no MP4
    /// is unfinished work and the pane says so rather than looking finished.
    private var deliverable: URL? {
        guard let file else { return nil }
        if file.pathExtension.lowercased() == "mp4" { return file }
        return MP4EncodeService.mp4(for: file, finished: project.scenesFolder)
    }

    private var isMaster: Bool { file?.pathExtension.lowercased() == "mkv" }

    /// The lossless master for this scene, whichever way in you came.
    private var masterFile: URL? {
        if isMaster { return file }
        guard let file else { return nil }
        let stem = file.deletingPathExtension().lastPathComponent
        return project.masterScenes.first {
            $0.deletingPathExtension().lastPathComponent == stem
        }
    }

    /// Which copies of this scene exist, in the order they came into being.
    ///
    /// A scene can exist three times over and they are not interchangeable:
    /// the disc is the only one that exists before any work, the master is
    /// what a re-cut comes from, and the MP4 is what ships. Switching between
    /// them is how you check that the cut you made is the cut you meant — so
    /// they are all offered whenever they are all there, rather than the
    /// newest one silently replacing the others.
    private var availableSources: [SceneSource] {
        var out: [SceneSource] = []
        if disc != nil { out.append(.disc) }
        if masterFile != nil { out.append(.master) }
        if deliverable != nil { out.append(.mp4) }
        return out
    }

    /// Defaults to the most finished copy, and falls back rather than showing
    /// nothing if the chosen one goes away mid-session (an encode finishing,
    /// a master swept).
    private var chosenSource: SceneSource {
        if let source, availableSources.contains(source) { return source }
        return availableSources.last ?? .disc
    }

    /// The file behind the chosen source; nil means play the disc.
    private var playingFile: URL? {
        switch chosenSource {
        case .disc:   return nil
        case .master: return masterFile
        case .mp4:    return deliverable
        }
    }

    /// Cast for this scene from the IAFD breakdown, falling back to whatever
    /// the filename carries.
    private var cast: [String] {
        if let number = sceneNumber,
           let credit = meta?.scenes.first(where: { $0.number == number }) {
            // EVERYBODY, men included — this is a page you read, not a filename
            // you build. `creditedNames` is the one place that splits a
            // breakdown row; this used to be a third copy of that logic, and
            // it split on "&" as well, so a name containing one became two
            // people here and one person everywhere else.
            let names = credit.creditedNames
            if !names.isEmpty { return names }
        }
        return project.performers
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Outside the padding: the picture spans the sheet. Inset
                    // on a white card it read as a thumbnail of the scene
                    // rather than as the scene.
                    player
                    VStack(alignment: .leading, spacing: 16) {
                        if availableSources.count > 1 { sourceBar }
                        actions
                        stills
                        if !onDiscOnly { cropControls }
                        factsGrid
                        if !cast.isEmpty { castRow }
                        if !onDiscOnly { notes }
                    }
                    .padding(16)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 640, idealWidth: 900, minHeight: 460, idealHeight: 760)
        .task(id: file) {
            #if DEBUG
            _ = SceneKind.selfTest
            #endif
            #if DEBUG
            CropDetector.selfTest()
            #endif
            guard let file else {
                facts = disc.map { SceneFacts.estimate(seconds: $0.duration) }
                // An unripped scene gets a record too, keyed by its chapter
                // span. Without one the heart had nothing to toggle.
                if let disc {
                    record = SceneStore.discRecord(project: project.folderURL,
                                                   titleIndex: disc.titleIndex,
                                                   chapters: disc.chapters)
                }
                return
            }
            let stored = SceneStore.record(project: project.folderURL, file: file)
            record = stored
            draftCrop = stored.crop
            facts = await SceneFacts.read(deliverable ?? file)
            stillImages = SceneStills.loadedFrames(for: deliverable ?? file)
        }
    }

    /// Which copy is playing. Only shown when there is more than one.
    private var sourceBar: some View {
        Picker("", selection: Binding(get: { chosenSource }, set: { source = $0 })) {
            ForEach(availableSources) { option in
                Text(option.label).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("The same scene, from the disc, the lossless master, or the finished MP4")
    }

    // MARK: - Thumbnails

    private var stills: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Thumbnails").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(generatingStills ? "Generating…" : "Generate") { makeStills() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(generatingStills || playingFile == nil)
                    .help(playingFile == nil
                          ? "Nothing cut yet — rip the scene first"
                          : "Eight frames spread across the scene")
            }
            if stillImages.contains(where: { $0 != nil }) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(stillImages.enumerated()), id: \.offset) { _, image in
                            if let image {
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 112, height: 63)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }
                    .padding(.bottom, 2)
                }
            } else if !generatingStills {
                Text("None yet.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func makeStills() {
        guard let video = playingFile else { return }
        generatingStills = true
        Task {
            await SceneStills.generate(for: video)
            let frames = SceneStills.loadedFrames(for: video)
            await MainActor.run {
                stillImages = frames
                generatingStills = false
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            if let cover = project.coverFront,
               let image = CoverThumbs.thumbnail(for: cover, maxPixel: 160) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .libraryBlur(width: 54)
                    .frame(width: 54, height: 78)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            VStack(alignment: .leading, spacing: 3) {
                // The DVD, small — you came from it and might be lost otherwise.
                Text(project.title + (project.year.map { " (\($0))" } ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(displayTitle)
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    kindMenu
                    // Only the state worth acting on is named. "MP4 ready" on
                    // a file whose own name ends .mp4 told you what you were
                    // already looking at.
                    if onDiscOnly {
                        tag("On the disc — nothing cut yet", .orange)
                    } else if isMaster && deliverable == nil {
                        tag("Master — no MP4 yet", .orange)
                    }
                }
            }
            Spacer()
            // Their own row, centred against each other. Sharing the header's
            // .top alignment lined the heart up with the cover art instead of
            // with the button beside it.
            HStack(spacing: 12) {
                Button {
                    toggleFavourite()
                } label: {
                    Image(systemName: record?.favourite == true ? "heart.fill" : "heart")
                        .font(.title3)
                        .foregroundStyle(record?.favourite == true ? Color.pink : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(record?.favourite == true ? "Remove from favourites" : "Mark as a favourite")

                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private var displayTitle: String {
        let base = file?.deletingPathExtension().lastPathComponent
            ?? "\(project.title) — chapters \(disc?.chapters.lowerBound ?? 0)–\(disc?.chapters.upperBound ?? 0)"
        guard let number = sceneNumber, record?.kind == .scene else { return base }
        let who = cast.prefix(2).joined(separator: " & ")
        return who.isEmpty ? "Scene \(number)" : "\(who) — Scene \(number)"
    }

    private var kindMenu: some View {
        Menu {
            ForEach(SceneKind.allCases, id: \.self) { kind in
                Button {
                    setKind(kind)
                } label: {
                    Label(kind.label, systemImage: record?.kind == kind ? "checkmark" : kind.symbol)
                }
            }
            if record?.kindByHand == true {
                Divider()
                Button("Use the app's suggestion") { setKind(nil) }
            }
        } label: {
            let kind = record?.kind ?? .other
            HStack(spacing: 4) {
                Image(systemName: kind.symbol).font(.caption2)
                Text(kind.label).font(.caption)
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.18), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(record?.kindByHand == true ? "Set by hand" : "Suggested from the filename — click to change")
    }

    private func tag(_ text: String, _ colour: Color) -> some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(colour.opacity(0.18), in: Capsule())
            .foregroundStyle(colour)
    }

    // MARK: - Player

    /// The MP4 when there is one, else the master — labelled either way, so
    /// "this is the finished copy" and "this is the lossless intermediate" are
    /// never confused for each other.
    /// A preview, not a viewing. 500 pt wide on a white ground — it sits above
    /// the facts and the crop controls, which are what this pane is for.
    ///
    /// The filename caption that used to sit under it is gone: the header
    /// already says which scene this is, and repeating it made the pane look
    /// like it had two titles.
    private var player: some View {
        // Edge to edge at the sheet's width, transport on the picture. It was
        // a 500 pt card on a white ground with the controls under it, which is
        // the right shape for a preview of something and the wrong one for the
        // thing itself.
        ZStack {
            if let playable = playingFile {
                VLCEmbeddedPlayer(url: playable,
                                  snapshotDirectory: project.screensFolder,
                                  chrome: .overlay)
                    // Switching source is a different file, so the player has
                    // to be rebuilt rather than re-pointed.
                    .id(playable.path)
            } else if let disc {
                // Straight to the scene's first chapter, so pressing play
                // starts where the scene starts rather than at the menu.
                VLCEmbeddedPlayer(url: disc.source,
                                  snapshotDirectory: project.screensFolder,
                                  discTitle: disc.titleIndex,
                                  discChapter: disc.chapters.lowerBound,
                                  chrome: .overlay)
                    .id("disc-\(disc.titleIndex)-\(disc.chapters.lowerBound)")
            }
            if let crop = draftCrop, !crop.isEmpty, let facts, facts.width > 0 {
                CropOverlay(crop: crop, sourceWidth: facts.width, sourceHeight: facts.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions

    private var actions: some View {
        HStack(spacing: 8) {
            // The point of the app, named after what it does rather than after
            // where the work goes.
            if let master = masterFile, deliverable == nil {
                Button {
                    viewModel.encodeToMP4(project, only: [master])
                    dismiss()
                } label: {
                    Label("Export to MP4", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .help("Encode this scene here with your HandBrake preset")
            }
            // Editing the marks is a different job from watching the scene,
            // so it is a button here rather than what a click on the card did.
            if let disc {
                Button {
                    viewModel.previewFile = nil
                    viewModel.openChapterPickerForTitle(project: project, titleIndex: disc.titleIndex)
                    dismiss()
                } label: {
                    Label("Edit Scene", systemImage: "slider.horizontal.3")
                }
                .help("Open the Scene Ripper on this title to move the boundaries")
            }
            if file != nil {
                Button {
                    if let file { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
            // Crop. These three were described in a comment as living "in the
            // action row with the other verbs" and were not in it — so
            // showCrop was written nowhere, detectCrop was called nowhere, and
            // the whole crop feature could only appear on a scene that already
            // had a crop saved. Which nothing could save.
            if file != nil {
                Button {
                    showCrop.toggle()
                } label: {
                    Label("Crop", systemImage: "crop")
                }
                .help("Trim black bars — top, bottom, left, right, applied when this becomes an MP4")

                if showCrop || !(draftCrop ?? record?.crop ?? SceneCrop()).isEmpty {
                    Button {
                        detectCrop()
                    } label: {
                        Label(detectingCrop ? "Looking…" : "Detect Black Bars",
                              systemImage: "wand.and.stars")
                    }
                    .disabled(detectingCrop)
                    .help("Sample the video and work the bars out for you")

                    if !(draftCrop ?? record?.crop ?? SceneCrop()).isEmpty {
                        Button("Reset") { apply(SceneCrop()) }
                            .help("Back to the full frame")
                    }
                }
            }
            Button {
                // A finished file opens straight in VLC — playInVLC is for
                // seeking into a DISC at a chapter, which is a different job.
                NSWorkspace.shared.open([deliverable ?? file].compactMap { $0 },
                                        withApplicationAt: URL(fileURLWithPath: "/Applications/VLC.app"),
                                        configuration: NSWorkspace.OpenConfiguration())
            } label: {
                Label("Open in VLC", systemImage: "play.rectangle")
            }
            .disabled(!FileManager.default.fileExists(atPath: "/Applications/VLC.app"))
            Spacer()
        }
    }

    // MARK: - Facts

    private var factsGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            factRow("File", file?.lastPathComponent ?? "not ripped yet — on the disc")
            if let facts {
                if let duration = facts.durationText { factRow("Duration", duration) }
                if let size = facts.sizeText { factRow("Size", size) }
                if let res = facts.resolution { factRow("Resolution", res) }
                if let fps = facts.frameRateText { factRow("Frame rate", fps) }
                if let codec = facts.codecText { factRow("Encoding", codec) }
                if let rate = facts.bitRateText { factRow("Bit rate", rate) }
            } else {
                factRow("Reading", "…")
            }
            factRow("Folder", file?.deletingLastPathComponent().lastPathComponent
                    ?? project.folderURL.lastPathComponent)
        }
        .font(.callout)
    }

    // MARK: - Crop

    /// Trim the black margins off, visually.
    ///
    /// The margins on these transfers are not decoration — they are what makes
    /// a 720×480 scene render as a small picture inside a big black frame on
    /// anything that respects the aspect. Cropping is a decision about the
    /// SCENE, so it is saved with the scene, and the encode reads it back out
    /// (see `runMP4Encode`) rather than being told at queue time — a crop
    /// chosen after queueing still lands.
    @ViewBuilder
    private var cropControls: some View {
        let source = draftCrop ?? record?.crop ?? SceneCrop()
        // Detect Black Bars, Crop and Reset live in the action row with the
        // other verbs; what is left here is the numbers they act on.
        if showCrop || !source.isEmpty || cropNote != nil {
        VStack(alignment: .leading, spacing: 8) {
            if let note = cropNote {
                Text(note).font(.caption2).foregroundStyle(.orange)
            }
            HStack(spacing: 14) {
                cropStepper("Top", source.top) { apply(with: \.top, $0) }
                cropStepper("Bottom", source.bottom) { apply(with: \.bottom, $0) }
                cropStepper("Left", source.left) { apply(with: \.left, $0) }
                cropStepper("Right", source.right) { apply(with: \.right, $0) }
            }
            if !source.isEmpty, let facts, facts.width > 0 {
                let c = source.evened
                Text("Encodes as \(facts.width - c.left - c.right)×\(facts.height - c.top - c.bottom)"
                     + " — applied when this master becomes an MP4")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        }
    }

    /// Steps of 2. HandBrake rejects an odd crop on chroma-subsampled video,
    /// so an odd number here would only be rounded away later.
    private func cropStepper(_ label: String, _ value: Int,
                             _ set: @escaping (Int) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Button { set(max(0, value - 2)) } label: { Image(systemName: "minus") }
                    .buttonStyle(.borderless)
                    .disabled(value <= 0)
                Text("\(value)")
                    .font(.callout.monospacedDigit())
                    .frame(minWidth: 26)
                Button { set(value + 2) } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
            }
        }
    }

    private func apply(with keyPath: WritableKeyPath<SceneCrop, Int>, _ value: Int) {
        var crop = draftCrop ?? record?.crop ?? SceneCrop()
        crop[keyPath: keyPath] = value
        apply(crop)
    }

    private func apply(_ crop: SceneCrop) {
        guard let facts, facts.width > 0, crop.fits(width: facts.width, height: facts.height) else {
            cropNote = "That would leave no picture."
            return
        }
        cropNote = nil
        draftCrop = crop
        guard let file else { return }
        var updated = record ?? SceneStore.record(project: project.folderURL, file: file)
        updated.crop = crop.isEmpty ? nil : crop
        updated.cropWidth = crop.isEmpty ? nil : facts.width
        updated.cropHeight = crop.isEmpty ? nil : facts.height
        SceneStore.save(updated, project: project.folderURL)
        record = updated
    }

    private func detectCrop() {
        guard !detectingCrop else { return }
        detectingCrop = true
        cropNote = nil
        Task {
            defer { detectingCrop = false }
            guard let ffmpeg = try? FFmpegService() else {
                cropNote = "ffmpeg isn't available."
                return
            }
            guard let target = deliverable ?? file,
                  let found = try? await CropDetector.detect(target, ffmpeg: ffmpeg) else {
                cropNote = "No black bars found — the picture already fills the frame."
                return
            }
            if found.crop.isEmpty {
                cropNote = "No black bars found — the picture already fills the frame."
            } else {
                apply(found.crop)
            }
        }
    }

    private func factRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private var castRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Cast").font(.caption).foregroundStyle(.secondary)
            FlowRow(spacing: 6) {
                ForEach(cast, id: \.self) { name in
                    Text(name)
                        .font(.callout)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                        .onTapGesture { viewModel.librarySearch = name.lowercased() }
                }
            }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Notes").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: Binding(
                get: { record?.note ?? "" },
                set: { text in
                    guard var r = record else { return }
                    r.note = text
                    record = r
                    viewModel.saveScene(r, project: project.folderURL)
                }
            ))
            .frame(minHeight: 60)
            .font(.callout)
            .scrollContentBackground(.hidden)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    // MARK: - Edits (saved as they're made)

    private func toggleFavourite() {
        guard var r = record else { return }
        r.favourite.toggle()
        record = r
        viewModel.saveScene(r, project: project.folderURL)
    }

    private func setKind(_ kind: SceneKind?) {
        guard var r = record else { return }
        if let kind {
            r.kind = kind
            r.kindByHand = true
        } else {
            r.kind = SceneKind.propose(filename: r.file)
            r.kindByHand = false
        }
        record = r
        viewModel.saveScene(r, project: project.folderURL)
    }
}

/// Which copy of a scene is being watched.
///
/// Not a progression — a scene keeps every copy it has. The disc is the only
/// one that exists before any work is done, the master is what a re-cut comes
/// from, and the MP4 is what ships; being able to put them side by side is how
/// you tell a bad cut from a bad encode.
enum SceneSource: String, CaseIterable, Identifiable {
    case disc, master, mp4

    var id: String { rawValue }

    var label: String {
        switch self {
        case .disc:   return "Disc"
        case .master: return "Master"
        case .mp4:    return "MP4"
        }
    }
}

/// The measurable facts about a scene file. Read once, off the main thread —
/// duration comes from AVFoundation rather than another ffprobe process.
struct SceneFacts {
    var durationText: String?
    var sizeText: String?
    var resolution: String?
    var frameRateText: String?
    var codecText: String?
    var bitRateText: String?
    /// Frame size in pixels — what the crop is measured against, so it is kept
    /// as numbers rather than only as the "720×480" label.
    var width = 0
    var height = 0

    /// What can be said about a scene that has not been cut yet: how long it
    /// runs, and roughly what it will weigh. The size is the DVD's own bitrate
    /// against the duration — an estimate, and labelled as one, because the
    /// alternative is a blank where a number belongs.
    static func estimate(seconds: Double) -> SceneFacts {
        var facts = SceneFacts()
        let minutes = Int(seconds) / 60, secs = Int(seconds) % 60
        facts.durationText = String(format: "%d:%02d", minutes, secs)
        // ponytail: 5.5 Mbps is the working figure for DVD video+audio; close
        // enough to answer "will this fit", which is the only question asked.
        let bytes = seconds * 5_500_000 / 8
        facts.sizeText = "~" + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        facts.resolution = "720 × 480"
        return facts
    }

    static func read(_ url: URL) async -> SceneFacts {
        var facts = SceneFacts()
        if let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil {
            facts.sizeText = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
            let total = Int(duration.seconds)
            facts.durationText = total >= 3600
                ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
                : String(format: "%d:%02d", total / 60, total % 60)
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            if let size = try? await track.load(.naturalSize) {
                facts.width = Int(size.width)
                facts.height = Int(size.height)
                facts.resolution = "\(facts.width)×\(facts.height)"
            }
            if let fps = try? await track.load(.nominalFrameRate), fps > 0 {
                facts.frameRateText = String(format: "%.2f fps", fps)
            }
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                facts.bitRateText = rate >= 1_000_000
                    ? String(format: "%.1f Mb/s", rate / 1_000_000)
                    : String(format: "%.0f kb/s", rate / 1000)
            }
            if let formats = try? await track.load(.formatDescriptions),
               let description = formats.first {
                facts.codecText = codecName(CMFormatDescriptionGetMediaSubType(description))
            }
        }
        return facts
    }

    /// A FourCC as something a person recognises. AVFoundation reports the
    /// raw subtype ('avc1', 'hvc1'), which is not what anyone calls it.
    static func codecName(_ subType: FourCharCode) -> String {
        switch subType {
        case kCMVideoCodecType_H264: "H.264"
        case kCMVideoCodecType_HEVC: "H.265"
        case kCMVideoCodecType_MPEG4Video: "MPEG-4"
        case kCMVideoCodecType_MPEG2Video: "MPEG-2"
        case kCMVideoCodecType_AppleProRes422: "ProRes 422"
        default:
            // Fall back to the tag itself rather than "unknown" — an
            // unrecognised codec is still worth reading off the file.
            String(bytes: [UInt8((subType >> 24) & 0xff), UInt8((subType >> 16) & 0xff),
                           UInt8((subType >> 8) & 0xff), UInt8(subType & 0xff)],
                   encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
        }
    }
}

/// The part of the frame that survives a crop, drawn over the preview: the
/// picture stays bright, the margins go dim. Showing what is CUT rather than
/// only what is kept is the difference between "is that enough?" and guessing.
struct CropOverlay: View {
    let crop: SceneCrop
    let sourceWidth: Int
    let sourceHeight: Int

    var body: some View {
        GeometryReader { geo in
            let scaleX = geo.size.width / CGFloat(max(sourceWidth, 1))
            let scaleY = geo.size.height / CGFloat(max(sourceHeight, 1))
            let kept = CGRect(x: CGFloat(crop.left) * scaleX,
                              y: CGFloat(crop.top) * scaleY,
                              width: geo.size.width - CGFloat(crop.left + crop.right) * scaleX,
                              height: geo.size.height - CGFloat(crop.top + crop.bottom) * scaleY)
            ZStack {
                Rectangle()
                    .fill(.black.opacity(0.55))
                    .reverseMask {
                        Rectangle().frame(width: kept.width, height: kept.height)
                            .position(x: kept.midX, y: kept.midY)
                    }
                Rectangle()
                    .stroke(Color.accentColor, lineWidth: 1.5)
                    .frame(width: kept.width, height: kept.height)
                    .position(x: kept.midX, y: kept.midY)
            }
        }
    }
}

extension View {
    /// Punch a hole in a shape — SwiftUI has `.mask` but not its inverse.
    func reverseMask<Mask: View>(@ViewBuilder _ mask: () -> Mask) -> some View {
        self.mask {
            Rectangle()
                .overlay(alignment: .center) { mask().blendMode(.destinationOut) }
        }
    }
}
