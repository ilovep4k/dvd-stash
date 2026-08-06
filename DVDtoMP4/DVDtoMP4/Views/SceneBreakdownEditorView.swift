import SwiftUI

/// The scene breakdown, as something you can correct.
///
/// Everything downstream of the breakdown treats it as fact — rip names, the
/// ripper's performer fields, the shelf's captions — and until now the only
/// way to change it was to edit metadata.md by hand or re-run a lookup that
/// would refuse to overwrite. A source listing a scene that isn't on the disc
/// (or splitting one into two) is common enough that the fact needed an owner.
///
/// Scene numbers are POSITIONS, not labels. Delete the third row and the
/// fourth becomes the third, because that is what "this scene isn't real"
/// means for everything that counts from the breakdown.
struct SceneBreakdownEditorView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    let project: DVDProject

    /// One row per scene: the text after "Scene N: ", which is the whole
    /// credit rather than just the lead name. The lead is derived from it on
    /// read, so editing the credit and editing the rip name are one action.
    @State private var credits: [Row] = []
    @State private var loaded = false
    @State private var error: String?

    private struct Row: Identifiable {
        let id = UUID()
        var text: String
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if credits.isEmpty {
                ContentUnavailableView {
                    Label("No breakdown yet", systemImage: "list.bullet.rectangle")
                } description: {
                    Text("Find Metadata brings one in. You can also add scenes here.")
                } actions: {
                    Button("Add a scene") { credits.append(Row(text: "")) }
                }
                .frame(maxHeight: .infinity)
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(minWidth: 460, idealWidth: 560, minHeight: 380, idealHeight: 520)
        .task {
            guard !loaded else { return }
            loaded = true
            credits = (ProjectMetadataService.read(projectFolder: project.folderURL)?.scenes ?? [])
                .sorted { $0.number < $1.number }
                .map { Row(text: Self.credit(of: $0)) }
        }
    }

    /// What a row shows. `detail` is the line as the source wrote it ("Scene
    /// 3: Marlee Danes, Mark Hollis"); the number is stripped because the row's
    /// POSITION is the number now, and leaving it in would let the text and
    /// the position disagree.
    static func credit(of scene: SceneCredit) -> String {
        guard let detail = scene.detail, !detail.isEmpty else { return scene.femalePerformer }
        guard let colon = detail.range(of: ": ") else { return detail }
        let head = detail[..<colon.lowerBound].lowercased()
        return head.hasPrefix("scene") ? String(detail[colon.upperBound...]) : detail
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Scene Breakdown").font(.headline)
                Text(project.title).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                credits.append(Row(text: ""))
            } label: {
                Label("Add Scene", systemImage: "plus")
            }
        }
        .padding(14)
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach($credits) { $row in
                    HStack(spacing: 10) {
                        // Renders the POSITION, not a stored number, so the
                        // renumbering is visible as it happens rather than
                        // being a surprise after saving.
                        Text("Scene \((credits.firstIndex { $0.id == row.id } ?? 0) + 1)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 74, alignment: .leading)
                        TextField("Performer, and anyone else in it", text: $row.text)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            credits.removeAll { $0.id == row.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Delete this scene — the ones after it move up")
                    }
                }
            }
            .padding(14)
        }
    }

    private var footer: some View {
        HStack {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else {
                Text("The rest of the section — source, year, full cast — is left alone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Save") { save() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(14)
    }

    private func save() {
        // Blank rows are a row somebody emptied instead of deleting. Treating
        // them as deletions is the only reading that doesn't leave a nameless
        // scene claiming a number.
        let kept = credits.map { $0.text.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        do {
            try ProjectMetadataService.saveBreakdown(kept, projectFolder: project.folderURL)
            viewModel.log("Breakdown: \(project.title) saved with \(kept.count) scene(s) by hand")
            viewModel.refreshProject(project)
            TitleScenes.invalidate()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
