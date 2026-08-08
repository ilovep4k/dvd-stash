import SwiftUI

/// Snapshotting a DVD photo gallery, by hand and on purpose.
///
/// This replaces "Extract Slideshow Photos", which tried to find the stills
/// automatically and on this library returned ONE frame. That is the shape of
/// a problem you can't solve by guessing harder: a DVD photo gallery is a
/// video of somebody paging through pictures, and there is nothing in the
/// stream that says "this frame is a photo and that one is a cross-fade". A
/// person looking at it knows instantly.
///
/// Manual mode: the title plays, and every snapshot is a decision. Auto-sample
/// mode: sample at regular intervals, dedupe with perceptual hashing, then
/// the user picks which to keep. Each photo is named from whoever is credited —
/// "Performer - DVD Title - Photo 3.jpg" — because the name is the only thing
/// that survives into the library.
struct PhotoSnapshotPanel: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Bindable var session: ChapterRipSession

    /// Who these photos are of. Seeded from the breakdown, editable to
    /// anything — a gallery is often the whole cast, or nobody in particular.
    @State private var performer = ""
    @State private var saved: [URL] = []

    /// Auto-sample state
    @State private var sampleMode: SampleMode = .manual
    @State private var sampleInterval = 5  // seconds
    @State private var isSampling = false
    @State private var sampleProgress = 0.0
    @State private var sampleMessage = ""
    @State private var candidates: [URL] = []
    @State private var selectedCandidates: Set<URL> = []
    /// Who each individual frame is of, when it isn't the panel-wide answer.
    /// A gallery is usually one person per run, but a "whole cast" gallery is
    /// several — and re-sampling per performer is a disc read per name.
    @State private var candidatePerformer: [URL: String] = [:]

    enum SampleMode { case manual, auto }

    private var screens: URL {
        session.project.folderURL.appendingPathComponent("Screens", isDirectory: true)
    }

    /// Names already used, so numbering continues across sessions rather than
    /// overwriting Photo 1 every time the panel is reopened.
    private var nextNumber: Int {
        let existing = ((try? FileManager.default.contentsOfDirectory(
            at: screens, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .map(\.lastPathComponent)
        var n = 1
        while existing.contains(where: { $0.hasSuffix("Photo \(n).jpg") }) { n += 1 }
        return n + saved.count
    }

    /// Which scene these photos belong to, or empty for none.
    ///
    /// It goes in the NAME rather than into a store of its own. That is how
    /// this library answers "which scene is this" for every other artefact —
    /// SceneRename joins a file to the IAFD breakdown by reading "Scene N" out
    /// of its filename, and the detail pane decides whether a scene is ripped
    /// the same way. A second place recording the same fact would be a second
    /// thing to keep true, and it would not survive the folder being copied to
    /// another machine, which the filename does.
    @State private var sceneTag = ""

    /// What a kept photo is written at.
    ///
    /// Note what this does NOT buy: the sampled frame is already a 720×480
    /// JPEG, and 720 IS a DVD frame's own width, so there is no larger
    /// original to go back to. ffmpeg wrote it at -q:v 4, roughly quality 88,
    /// which means this is a small step DOWN and not up. It is here so the
    /// output is one predictable format at one predictable size whatever the
    /// frame cache happened to hold — and so the number is in one place if it
    /// ever wants changing.
    ///
    /// It wanted changing: this is now the same medium every other stored JPEG
    /// in the app uses, rather than a fourth number nobody could reconcile.
    private static let photoQuality = ImageOptimizer.quality

    /// Re-encode rather than copy. Reads the bitmap straight out of the file
    /// instead of round-tripping through NSImage, which resamples by DPI and
    /// would quietly change the pixel dimensions.
    private func writeJPEG(from source: URL, to dest: URL) throws {
        guard let data = try? Data(contentsOf: source),
              let bitmap = NSBitmapImageRep(data: data),
              let jpeg = bitmap.representation(
                  using: .jpeg, properties: [.compressionFactor: Self.photoQuality])
        else { throw CocoaError(.fileWriteUnknown) }
        try jpeg.write(to: dest)
    }

    private func photoName(number: Int, who overrideWho: String? = nil) -> String {
        let who = (overrideWho ?? performer).trimmingCharacters(in: .whitespaces)
        let scene = sceneTag.trimmingCharacters(in: .whitespaces)
        var stem = who.isEmpty ? session.project.title : "\(who) - \(session.project.title)"
        if !scene.isEmpty { stem += " - \(scene)" }
        return "\(stem) - Photo \(number).jpg".replacingOccurrences(of: "/", with: "-")
    }

    private func photoName() -> String { photoName(number: nextNumber) }

    private func performSampling() {
        Task {
            isSampling = true
            sampleProgress = 0.0
            sampleMessage = "Starting..."
            candidates.removeAll()
            selectedCandidates.removeAll()
            candidatePerformer.removeAll()

            guard let source = session.project.source ?? session.project.discs.compactMap(\.source).first else {
                sampleMessage = "No disc source found"
                isSampling = false
                return
            }

            do {
                candidates = try await SlideshowSampler.sample(
                    project: session.project,
                    source: source.url,
                    title: session.title,
                    intervalSeconds: sampleInterval
                ) { @MainActor progress, message in
                    sampleProgress = progress
                    sampleMessage = message
                }
                // The run ends by SAYING what it got. Every outcome here used
                // to render identically to never having pressed the button:
                // the message only showed while isSampling was true, so a
                // guard, a throw and an empty result all left a blank panel.
                sampleMessage = candidates.isEmpty
                    ? "Sampled the title and found no usable frames — try a shorter interval"
                    : "\(candidates.count) unique frame\(candidates.count == 1 ? "" : "s") — pick the ones to keep"
                viewModel.log("Sampled \(candidates.count) frames from title \(session.title.index)")
            } catch {
                sampleMessage = "Sampling failed: \(error.localizedDescription)"
                viewModel.log("Sampling error: \(error)")
            }

            isSampling = false
        }
    }

    /// Everything selected, straight into the project's DVD Images folder
    /// under the names the sampler already gave them.
    ///
    /// The other button asks who each photo is of, and for a gallery that is
    /// nobody in particular — a menu screen, a cover shoot, a box of stills —
    /// that question has no answer and blocks the save. This is the way out:
    /// the frames land somewhere, and naming them stays possible later.
    private func saveToDVDImages() {
        Task {
            let folder = session.project.folderURL
                .appendingPathComponent("DVD Images", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stem = session.project.title.replacingOccurrences(of: "/", with: "-")
            var number = 1
            let existing = Set(((try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .map(\.lastPathComponent))
            for url in candidates.filter({ selectedCandidates.contains($0) }) {
                while existing.contains("\(stem) - Image \(number).jpg") { number += 1 }
                let name = "\(stem) - Image \(number).jpg"
                number += 1
                let dest = folder.appendingPathComponent(name)
                do {
                    try writeJPEG(from: url, to: dest)
                    saved.append(dest)
                    viewModel.log("Image: \(name)")
                } catch {
                    viewModel.log("Failed to save \(name): \(error)")
                }
            }
            candidates.removeAll()
            selectedCandidates.removeAll()
            candidatePerformer.removeAll()
            SlideshowSampler.clearCache(project: session.project, title: session.title.index)
        }
    }

    private func saveCandidates() {
        Task {
            // Numbered from ONE directory read, not one per photo: nextNumber
            // lists Screens/ every time it is asked, and Screens/ is on the
            // NAS. Saving twenty photos was twenty SMB listings.
            var number = nextNumber
            // Grid order, which is disc order — the same order the column
            // showed and numbered. Sorting by filename happens to agree
            // (sample_000, sample_001…) but agreeing by accident is how the
            // preview and the file drift apart the day the naming changes.
            for url in candidates.filter({ selectedCandidates.contains($0) }) {
                let name = photoName(number: number, who: candidatePerformer[url])
                number += 1
                let dest = screens.appendingPathComponent(name)
                do {
                    try writeJPEG(from: url, to: dest)
                    saved.append(dest)
                    viewModel.log("Photo: \(name)")
                    viewModel.logProjectEvent(session.project.folderURL, "Saved \(name)")
                } catch {
                    viewModel.log("Failed to save \(name): \(error)")
                }
            }
            candidates.removeAll()
            selectedCandidates.removeAll()
            candidatePerformer.removeAll()
            SlideshowSampler.clearCache(project: session.project, title: session.title.index)
        }
    }

    /// Which scene a batch belongs to, picked before saving.
    ///
    /// Free text with a menu in front of it, rather than a menu alone: the
    /// gallery on a disc is as often "the whole cast" or a bonus set as it is
    /// one of the scenes that got ripped.
    private var sceneTagField: some View {
        HStack(spacing: 8) {
            Text("Part of")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("no scene", text: $sceneTag)
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)
            Menu {
                Button("No scene — just the title") { sceneTag = "" }
                if !session.groups.isEmpty {
                    Divider()
                    ForEach(session.groups) { group in
                        Button(group.label) { sceneTag = group.label }
                    }
                }
            } label: {
                Image(systemName: "film.stack")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Use one of this title's scenes, or type anything")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Mode selector
            Picker("", selection: $sampleMode) {
                Text("Manual").tag(SampleMode.manual)
                Text("Auto-Sample").tag(SampleMode.auto)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)

            if sampleMode == .manual {
                manualModeView
            } else {
                autoSampleModeView
            }
        }
        .onAppear {
            if performer.isEmpty {
                performer = session.creditsScenes.first?.femalePerformer
                    ?? session.project.performers.first ?? ""
            }
        }
    }

    private var manualModeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Play the gallery and press the camera for every photo worth keeping. "
                 + "Each one lands in Screens/.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(2.75)

            performerRow

            if let source = session.project.source ?? session.project.discs.compactMap(\.source).first {
                VLCEmbeddedPlayer(
                    url: source.url,
                    snapshotDirectory: screens,
                    onSnapshot: { file in
                        saved.append(file)
                        viewModel.log("Photo: \(file.lastPathComponent)")
                        viewModel.logProjectEvent(session.project.folderURL,
                                                  "Saved \(file.lastPathComponent)")
                    },
                    discTitle: session.title.index,
                    snapshotName: photoName
                )
                .frame(minHeight: 320)
                .id(session.title.index)
            } else {
                Label("No disc in this project to play", systemImage: "opticaldiscdrive")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !saved.isEmpty {
                savedPhotosView
            }
        }
    }

    private var autoSampleModeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sample the gallery at regular intervals, dedupe consecutive frames, then pick which photos to keep.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(2.75)

            performerRow

            HStack(spacing: 12) {
                Text("Interval")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: Binding(get: { Double(sampleInterval) },
                                     set: { sampleInterval = Int($0) }),
                       in: 1...30, step: 1)
                Text("\(sampleInterval)s")
                    .font(.caption.weight(.medium))
                    .frame(width: 35)
            }

            HStack(spacing: 8) {
                Button(action: performSampling) {
                    Label("Sample Gallery", systemImage: "photo.on.rectangle")
                }
                .disabled(isSampling || (session.project.source == nil && session.project.discs.allSatisfy { $0.source == nil }))

                if isSampling {
                    ProgressView(value: sampleProgress)
                        .frame(maxWidth: 200)
                }
                // Outside the isSampling branch on purpose: the only moment
                // the result matters is after the run, which is exactly when
                // this used to disappear.
                if !sampleMessage.isEmpty {
                    Text(sampleMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !candidates.isEmpty {
                candidateGridView
            }

            if !saved.isEmpty {
                savedPhotosView
            }
        }
    }

    private var performerRow: some View {
        HStack(spacing: 8) {
            Text("Photos of")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("nobody in particular", text: $performer)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
            if !session.creditsPerformers.isEmpty {
                Menu {
                    Button("No one — just the title") { performer = "" }
                    Divider()
                    ForEach(session.creditsPerformers, id: \.name) { person in
                        Button(person.female ? person.name : "\(person.name) ♂") {
                            performer = person.name
                        }
                    }
                } label: {
                    Image(systemName: "person.crop.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Pick from the scene breakdown's cast")
            }
            Spacer()
            if sampleMode == .manual {
                Text("Next: \(photoName())")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var candidateGridView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(candidates.count) candidate\(candidates.count == 1 ? "" : "s")")
                    .font(.caption.weight(.medium))
                Text("— \(selectedCandidates.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 8) {
                    Button("Keep All") {
                        selectedCandidates = Set(candidates)
                    }
                    Button("Keep None") {
                        selectedCandidates.removeAll()
                    }
                }
                .font(.caption)
            }

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
                    ForEach(candidates, id: \.self) { url in
                        candidateCell(url)
                    }
                }
            }
            .frame(maxHeight: 300)

            if !selectedCandidates.isEmpty {
                Divider()
                Text("Keeping \(selectedCandidates.count)")
                    .font(.caption.weight(.medium))
                selectedColumn
                HStack(spacing: 10) {
                    Button(action: saveCandidates) {
                        Label("Save \(selectedCandidates.count) Photo\(selectedCandidates.count == 1 ? "" : "s")",
                              systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    Button(action: saveToDVDImages) {
                        Label("Just Save to DVD Images", systemImage: "photo.stack")
                    }
                    .help("Skip the names — everything selected goes to the project's "
                          + "DVD Images folder as-is")
                    sceneTagField
                    Spacer(minLength: 4)
                    Text(photoName())
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func candidateCell(_ url: URL) -> some View {
        let isSelected = selectedCandidates.contains(url)
        return VStack(spacing: 4) {
            Group {
                if let image = NSImage(contentsOf: url) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .libraryBlur(width: 100)
                        .frame(height: 100)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.gray.opacity(0.3))
                        .frame(height: 100)
                }
            }
            // The Scene Ripper's own selected-chip treatment: a blue border
            // round the picture, not a badge on top of it. A badge covers the
            // part of the frame you are deciding about.
            .overlay(RoundedRectangle(cornerRadius: 4)
                .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2))
            .onTapGesture {
                if isSelected {
                    selectedCandidates.remove(url)
                } else {
                    selectedCandidates.insert(url)
                }
            }
            Text(url.lastPathComponent)
                .font(.caption2)
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 100)
        }
    }

    /// The picked frames, one per row, each with who is in it.
    ///
    /// The grid answers "which ones" and this answers "who" — two questions
    /// that were sharing one cell, where the name had 100 pt to live in and
    /// the unpicked frames were being asked a question about photos nobody
    /// had chosen. Rows keep the order of the grid, which is the order they
    /// come off the disc, which is the order they get numbered.
    private var selectedColumn: some View {
        let picked = candidates.filter { selectedCandidates.contains($0) }
        // ONE directory listing for the whole column, not one per row: Screens/
        // is on the NAS and this rebuilds on every keystroke.
        let base = nextNumber
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(picked.enumerated()), id: \.element) { index, url in
                HStack(spacing: 10) {
                    if let image = CoverThumbs.thumbnail(for: url, maxPixel: 200) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .libraryBlur(width: 76)
                            .frame(width: 76, height: 50)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    photoPerformerField(url)
                        .frame(width: 210)
                    Text(photoName(number: base + index, who: candidatePerformer[url]))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button {
                        selectedCandidates.remove(url)
                        candidatePerformer[url] = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Take this one out of the batch")
                }
                .padding(6)
                .background(Color.accentColor.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    /// Who this one photo is of — the Scene Ripper's field, with the picker
    /// inside it. Blank means the name at the top of the panel.
    private func photoPerformerField(_ url: URL) -> some View {
        HStack(spacing: 4) {
            TextField(performer.isEmpty ? "nobody in particular" : performer,
                      text: Binding(get: { candidatePerformer[url] ?? "" },
                                    set: { candidatePerformer[url] = $0.isEmpty ? nil : $0 }))
                .textFieldStyle(.plain)
            if !session.creditsPerformers.isEmpty {
                Menu {
                    Button("Same as above\(performer.isEmpty ? "" : " — \(performer)")") {
                        candidatePerformer[url] = nil
                    }
                    Section("Cast") {
                        let cast = session.creditsPerformers.filter(\.female)
                            + session.creditsPerformers.filter { !$0.female }
                        ForEach(cast, id: \.name) { person in
                            Button(person.female ? person.name : "\(person.name) ♂") {
                                candidatePerformer[url] = person.name
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Pick from the movie's cast")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.background.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary, lineWidth: 1))
    }

    private var savedPhotosView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(saved.count) photo\(saved.count == 1 ? "" : "s") saved")
                .font(.caption.weight(.medium))
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(saved, id: \.self) { file in
                        VStack(spacing: 3) {
                            if let image = CoverThumbs.thumbnail(for: file, maxPixel: 220) {
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .libraryBlur(width: 130)
                                    .frame(height: 78)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            Text(file.lastPathComponent)
                                .font(.caption2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 130)
                        }
                        .contextMenu {
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: "")
                            }
                            Button("Delete", role: .destructive) {
                                try? FileManager.default.removeItem(at: file)
                                saved.removeAll { $0 == file }
                            }
                        }
                    }
                }
            }
        }
    }
}
