import SwiftUI

/// What the boxes have been saying that we don't understand yet.
///
/// The Features list on a store page names the titles a disc carries — Slide
/// Show, Behind the Scenes, Previews — and `DiscFeature` maps the wordings it
/// knows. Studios write these a hundred ways, so rather than inventing rules
/// for wordings that may never appear, every wording is COUNTED and the ones
/// nothing recognises are listed here. After a handful of organizes this
/// answers "what else has come through?" with evidence.
struct DiscFeatureReport: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var expanded = false

    var body: some View {
        let unknown = viewModel.unrecognisedFeatures
        let known = FeatureVocabulary.all().count
        DisclosureGroup(isExpanded: $expanded) {
            if unknown.isEmpty {
                Text(known == 0
                     ? "Nothing recorded yet — organize a few discs with AdultEmpire in the chain."
                     : "Every wording seen so far is either mapped to a title type or "
                       + "deliberately ignored.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(unknown, id: \.feature) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(row.count)×")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 26, alignment: .trailing)
                            Text(row.feature)
                                .font(.caption2.weight(.medium))
                            Text(row.examples.prefix(2).joined(separator: ", "))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Text("A wording that keeps appearing is worth a rule in DiscFeature.mapping.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 2)
                }
            }
            HStack(spacing: 8) {
                Button("Reveal File") {
                    NSWorkspace.shared.selectFile(FeatureVocabulary.fileURL.path,
                                                  inFileViewerRootedAtPath: "")
                }
                .controlSize(.small)
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                Text("Disc features seen")
                    .font(.caption.weight(.medium))
                Text(unknown.isEmpty
                     ? "\(known) wording\(known == 1 ? "" : "s"), all understood"
                     : "\(unknown.count) not recognised yet")
                    .font(.caption2)
                    .foregroundStyle(unknown.isEmpty ? Color.secondary : Color.orange)
            }
            .contentShape(Rectangle())
        }
    }
}
