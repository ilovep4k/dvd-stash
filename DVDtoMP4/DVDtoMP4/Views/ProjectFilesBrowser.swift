import SwiftUI

// The project's actual folder, as a Finder-style list.
//
// The Files section used to show only the files sitting at the project root,
// which meant the thing you were looking at was not the folder — Scenes/,
// Source/ and Metadata/ were somewhere else entirely, or nowhere. Now it is
// the folder: carets expand subfolders in place, single click selects, double
// click opens the item exactly as Finder would.
//
// The tree is FLATTENED into rows rather than nested DisclosureGroups. Nested
// groups each keep their own expansion state, so a refresh collapses the
// world; one expanded set at this level survives, and selection can highlight
// across depths without every level needing to know about it.
struct ProjectFilesBrowser: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let root: URL
    let project: DVDProject

    @State private var expanded: Set<URL> = []
    @State private var selection: URL?

    private struct Row: Identifiable {
        let url: URL
        let depth: Int
        let isDirectory: Bool
        var id: URL { url }
    }

    /// Depth-first, expanded folders only. Folders lead at each level, the way
    /// Finder's list view sorts them.
    private var rows: [Row] {
        func build(_ directory: URL, depth: Int) -> [Row] {
            let children = FileTreeView.children(of: directory)
            let folders = children.filter { isDirectory($0) }
            let files = children.filter { !isDirectory($0) }
            return (folders + files).flatMap { url -> [Row] in
                let directory = isDirectory(url)
                let row = Row(url: url, depth: depth, isDirectory: directory)
                guard directory, expanded.contains(url) else { return [row] }
                return [row] + build(url, depth: depth + 1)
            }
        }
        return build(root, depth: 0)
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(rows) { row in
                self.row(row)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Click the empty space to drop the selection, as a file list should.
        .contentShape(Rectangle())
        .onTapGesture { selection = nil }
    }

    @ViewBuilder
    private func row(_ row: Row) -> some View {
        let isSelected = selection == row.url
        HStack(spacing: 4) {
            // The caret is its own hit target: expanding a folder and
            // selecting it are different intentions.
            Group {
                if row.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded.contains(row.url) ? 90 : 0))
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                        .onTapGesture { toggle(row.url) }
                } else {
                    Color.clear.frame(width: 12, height: 12)
                }
            }
            .padding(.leading, CGFloat(row.depth) * 14)

            if row.isDirectory {
                Label(row.url.lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(childCount(row.url))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                FileRowView(url: row.url)
            }
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 4)
        .background(isSelected ? Color.accentColor.opacity(0.25) : .clear,
                    in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        // Double-click FIRST. SwiftUI matches tap gestures in the order they
        // are attached, so a single-click handler declared first swallows the
        // double click and "open" never fires.
        .onTapGesture(count: 2) { open(row) }
        .onTapGesture { selection = row.url }
        .contextMenu { menu(for: row) }
        .help(row.isDirectory ? "Double-click to open in Finder" : "Double-click to open")
    }

    @ViewBuilder
    private func menu(for row: Row) -> some View {
        Button(row.isDirectory ? "Open in Finder" : "Open") { open(row) }
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([row.url])
        }
        if !row.isDirectory {
            Button("Preview here") { viewModel.previewFile = row.url }
        }
        if ["jpg", "jpeg", "png", "webp"].contains(row.url.pathExtension.lowercased()) {
            Divider()
            Button("Use as Front Cover") { viewModel.useAsCover(row.url, front: true, for: project) }
            Button("Use as Back Cover") { viewModel.useAsCover(row.url, front: false, for: project) }
        }
    }

    /// What Finder would do: a folder opens in Finder, a file opens in
    /// whatever owns it.
    private func open(_ row: Row) {
        selection = row.url
        if row.isDirectory {
            NSWorkspace.shared.activateFileViewerSelecting([row.url])
        } else {
            NSWorkspace.shared.open(row.url)
        }
    }

    private func toggle(_ url: URL) {
        if expanded.contains(url) { expanded.remove(url) } else { expanded.insert(url) }
    }

    private func childCount(_ url: URL) -> String {
        let count = FileTreeView.children(of: url).count
        return count == 1 ? "1 item" : "\(count) items"
    }
}
