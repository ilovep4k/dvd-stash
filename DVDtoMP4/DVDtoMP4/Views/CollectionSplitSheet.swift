import SwiftUI

/// What splitting this folder would do, before it does any of it.
///
/// A preview rather than a yes/no, because the answer to "is this seven films
/// or one film on seven discs?" is read off filenames, and the person who
/// named them is the one who can tell at a glance. Every row here is a move
/// that is about to happen to their only copy.
struct CollectionSplitSheet: View {
    let plan: CollectionSplit.Plan
    /// Split, then dismiss.
    let onSplit: () -> Void
    /// Leave the folder as one project and organize it the way it is.
    let onOrganizeAnyway: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(plan.members) { member in
                        row(member)
                    }
                }
                .padding(14)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 460)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(plan.parent.lastPathComponent) holds \(plan.members.count) films")
                .font(.headline)
            // The reason this matters, in the terms the user already thinks in:
            // everything the app makes is per-project.
            Text("Sharing one folder means sharing one cover, one metadata.md and one "
                 + "scene breakdown — so only one of the \(plan.members.count) can ever be "
                 + "finished. Splitting gives each film its own project inside "
                 + "**\(plan.destination.lastPathComponent)**.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
    }

    private func row(_ member: CollectionSplit.Member) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "folder.fill")
                .foregroundStyle(.tint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(member.name)
                    .font(.body.weight(.medium))
                ForEach(member.sources, id: \.url) { source in
                    Text(source.url.lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                if !member.artwork.isEmpty {
                    Text("+ \(member.artwork.count) image\(member.artwork.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            // The fact that decides whether a row is right: two discs under one
            // name is a set, and a set staying together is the whole point.
            if member.sources.count > 1 {
                Text("\(member.sources.count) discs")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var footer: some View {
        HStack {
            Text("\(plan.fileCount) file(s) move. Nothing is copied or deleted.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Organize as One Folder") {
                dismiss()
                onOrganizeAnyway()
            }
            Button("Split into \(plan.members.count) Projects") {
                dismiss()
                onSplit()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(14)
    }
}
