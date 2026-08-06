import SwiftUI

// Right-hand preview panel — takes the Activity panel's slot while a file is
// selected in the project browser. Videos AND DVD ISOs play inline through
// the embedded VLC engine (libvlc from the installed VLC.app — every codec,
// no remuxing), images render, text files show their contents, everything
// else gets an icon + Open buttons. Closing the preview returns the panel to
// the Activity log.
struct PreviewPane: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let url: URL

    private static let videoExtensions: Set<String> = ["mkv", "mp4", "avi", "mpg", "vob", "m4v", "mov", "webm", "wmv", "iso", "img"]
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "tif", "tiff"]
    private static let textExtensions: Set<String> = ["md", "txt", "log", "nfo"]

    private var isDirectory: Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// The library project this file lives in, if any.
    private var containingProject: DVDProject? {
        viewModel.projects.first { url.path.hasPrefix($0.folderURL.path + "/") }
    }

    /// Frame grabs land in the project's Screens/ folder; for videos outside
    /// the library they land next to the file.
    private var snapshotDirectory: URL {
        containingProject?.folderURL.appendingPathComponent("Screens")
            ?? url.deletingLastPathComponent()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if isDirectory {
                    Button {
                        viewModel.previewFile = url.deletingLastPathComponent()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .help("Up to \(url.deletingLastPathComponent().lastPathComponent)")
                }
                Text(url.lastPathComponent)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.path)
                Spacer()
                Button {
                    viewModel.previewFile = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Close the preview (back to Activity)")
            }
            .padding(8)
            Divider()

            // The card auto-sizes to what's being previewed — video keeps its
            // aspect, images fit, text scrolls inside a bounded height.
            content
                .frame(maxWidth: .infinity)

            Divider()
            HStack(spacing: 10) {
                Button {
                    NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
                if Self.videoExtensions.contains(url.pathExtension.lowercased()) {
                    Button {
                        viewModel.openSceneEditor(url: url)
                    } label: {
                        Image(systemName: "film.stack")
                    }
                    .buttonStyle(.borderless)
                    .help("Open in the Scene Marker Editor")
                }
                Spacer()
                if !isDirectory, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private var content: some View {
        let ext = url.pathExtension.lowercased()
        if isDirectory {
            // Finder-style: a folder's contents list in the panel; click a
            // file to open it big here, click a folder to drill in.
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let items = FileTreeView.children(of: url)
                    if items.isEmpty {
                        Text("Empty folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                    ForEach(items, id: \.self) { item in
                        let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                        HStack(spacing: 6) {
                            Image(systemName: isDir ? "folder" : FileRowView.iconName(for: item))
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            Text(item.lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if isDir {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                        .onTapGesture { viewModel.previewFile = item }
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 440)
        } else if Self.videoExtensions.contains(ext) {
            VLCEmbeddedPlayer(url: url,
                              snapshotDirectory: snapshotDirectory,
                              onSnapshot: { saved in
                                  viewModel.log("Frame grab: \(saved.lastPathComponent)")
                                  if let project = containingProject {
                                      viewModel.logProjectEvent(project.folderURL, "Frame grab: \(saved.lastPathComponent)")
                                      Task { @MainActor in
                                          try? await Task.sleep(for: .seconds(1))
                                          viewModel.refreshProject(project)
                                      }
                                  }
                              },
                              discTitle: viewModel.previewDiscTitle,
                              discChapter: viewModel.previewDiscChapter,
                              // Clearing the title changes the .id below, which
                              // rebuilds the player — and a dvd:// MRL with no
                              // title starts at the disc's own menu. No new
                              // plumbing; the rebuild was already the mechanism.
                              onPlayWholeDisc: viewModel.previewDiscTitle == nil ? nil : {
                                  viewModel.previewDiscTitle = nil
                                  viewModel.previewDiscChapter = nil
                              })
                // Title/chapter are part of WHAT is playing, not just where —
                // dvdnav takes them in the MRL, so changing one has to build a
                // new player rather than seek an existing one.
                .id("\(url.path)#\(viewModel.previewDiscTitle ?? 0):\(viewModel.previewDiscChapter ?? 0)")
        } else if Self.imageExtensions.contains(ext), let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .libraryBlur(width: 500)
                .frame(maxWidth: .infinity, maxHeight: 520)
        } else if ext == "md", let text = try? String(contentsOf: url, encoding: .utf8) {
            ScrollView {
                MarkdownLines(text: text)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 460)
        } else if Self.textExtensions.contains(ext),
                  let text = try? String(contentsOf: url, encoding: .utf8) {
            // One row per line — event logs read as events, not a run-on blob.
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()),
                            id: \.offset) { _, line in
                        Text(String(line))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 400)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text(url.lastPathComponent)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("Open") { NSWorkspace.shared.open(url) }
            }
            .padding()
        }
    }
}

// MARK: - Markdown rendering

/// Lightweight renderer for the house .md formats (metadata.md, disc-info.md):
/// #/## headings, bulleted lists with indent, inline markdown elsewhere.
struct MarkdownLines: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()),
                    id: \.offset) { _, raw in
                let line = String(raw)
                if line.hasPrefix("# ") {
                    Text(line.dropFirst(2))
                        .font(.title3.bold())
                        .padding(.top, 2)
                } else if line.hasPrefix("## ") {
                    Text(line.dropFirst(3))
                        .font(.headline)
                        .padding(.top, 8)
                } else if line.hasPrefix("  - ") {
                    HStack(alignment: .top, spacing: 5) {
                        Text("◦").foregroundStyle(.tertiary)
                        Text(inline(String(line.dropFirst(4))))
                    }
                    .padding(.leading, 16)
                    .font(.caption)
                } else if line.hasPrefix("- ") {
                    HStack(alignment: .top, spacing: 5) {
                        Text("•").foregroundStyle(.secondary)
                        Text(inline(String(line.dropFirst(2))))
                    }
                    .font(.callout)
                } else if line.isEmpty {
                    Spacer().frame(height: 1)
                } else {
                    Text(inline(line)).font(.callout)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inline(_ string: String) -> AttributedString {
        (try? AttributedString(markdown: string)) ?? AttributedString(string)
    }
}
