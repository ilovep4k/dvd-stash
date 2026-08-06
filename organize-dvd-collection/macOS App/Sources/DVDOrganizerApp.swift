import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct DVDOrganizerApp: App {
    var body: some Scene {
        WindowGroup("DVD Organizer") {
            ContentView()
                .frame(minWidth: 520, minHeight: 460)
        }
        .windowResizability(.contentSize)
    }
}

private struct ContentView: View {
    @StateObject private var organizer = OrganizerViewModel()
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "opticaldiscdrive.fill")
                .font(.system(size: 52))
                .foregroundStyle(.tint)

            VStack(spacing: 6) {
                Text("DVD Organizer")
                    .font(.title.bold())
                Text("Drop one DVD title folder to organize it safely.")
                    .foregroundStyle(.secondary)
            }

            dropZone

            HStack(spacing: 12) {
                Button("Choose Folder…") {
                    organizer.chooseFolder()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Organize Folder") {
                    organizer.organizeSelectedFolder()
                }
                .buttonStyle(.borderedProminent)
                .disabled(organizer.selectedFolder == nil || organizer.isOrganizing)

                if organizer.isOrganizing {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(organizer.statusTitle)
                    .font(.headline)
                Text(organizer.statusDetail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))

            if let logURL = organizer.lastLogURL {
                HStack {
                    Text("Latest log: \(logURL.lastPathComponent)")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button("Show Logs") {
                        organizer.revealLogs()
                    }
                }
                .frame(maxWidth: .infinity)
            }

            Text("The app only changes the folder you select. Existing files are never overwritten; unknown files remain in place.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
    }

    private var dropZone: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 30))
            Text(organizer.selectedFolder?.lastPathComponent ?? "Drop a folder here")
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(organizer.selectedFolder == nil ? "Finder folder only" : organizer.selectedFolder?.path ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, minHeight: 130)
        .padding()
        .background(isDropTargeted ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 2, dash: [8]))
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted, perform: organizer.receiveDrop)
    }
}

@MainActor
private final class OrganizerViewModel: ObservableObject {
    @Published private(set) var selectedFolder: URL?
    @Published private(set) var isOrganizing = false
    @Published private(set) var statusTitle = "Choose a folder"
    @Published private(set) var statusDetail = "Select or drop a DVD title folder to grant this app access."
    @Published private(set) var lastLogURL: URL?

    private let bookmarkKey = "selectedFolderBookmark"
    private var marketplaceLookup: MarketplaceLookupController?

    init() {
        restoreFolderBookmark()
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a DVD Title Folder"
        panel.message = "The app will organize only the folder you choose."
        panel.prompt = "Use Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            selectFolder(url)
        }
    }

    func receiveDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, _ in
            let url: URL?
            if let droppedURL = item as? URL {
                url = droppedURL
            } else if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else {
                url = nil
            }

            DispatchQueue.main.async {
                guard let url else {
                    self?.setFailure("The dropped item could not be read.")
                    return
                }
                self?.selectFolder(url)
            }
        }
        return true
    }

    func organizeSelectedFolder() {
        guard let folder = selectedFolder else { return }

        isOrganizing = true
        statusTitle = "Organizing \(folder.lastPathComponent)…"
        statusDetail = "Keeping original media safe while the folder is organized."

        Task {
            do {
                let result = try await OrganizerRunner.run(folder: folder)
                statusTitle = "Organization complete"
                statusDetail = result
                lastLogURL = OrganizerRunner.latestLogURL()
                startMarketplaceLookupIfNeeded(for: folder)
            } catch {
                if let logURL = (error as? OrganizerRunnerError)?.logURL {
                    lastLogURL = logURL
                }
                setFailure(error.localizedDescription)
            }
            isOrganizing = false
        }
    }

    func revealLogs() {
        guard let logURL = lastLogURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([logURL])
    }

    private func startMarketplaceLookupIfNeeded(for folder: URL) {
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent("metadata.md").path) else { return }

        marketplaceLookup = MarketplaceLookupController(
            folder: folder,
            onStatus: { [weak self] title, detail in
                self?.statusTitle = title
                self?.statusDetail = detail
            },
            onCompletion: { [weak self] result in
                switch result {
                case let .success(output):
                    self?.statusTitle = "Marketplace metadata imported"
                    self?.statusDetail = output
                case let .failure(error):
                    self?.setFailure(error.localizedDescription)
                }
                self?.lastLogURL = OrganizerRunner.latestLogURL()
                self?.marketplaceLookup = nil
            }
        )
        marketplaceLookup?.show()
    }

    private func selectFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                setFailure("Choose a folder, not a file.")
                return
            }

            let bookmark = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
            selectedFolder = url
            statusTitle = "Folder access granted"
            statusDetail = "Ready to organize \(url.lastPathComponent)."
        } catch {
            setFailure("Folder access could not be saved: \(error.localizedDescription)")
        }
    }

    private func restoreFolderBookmark() {
        guard let bookmark = UserDefaults.standard.data(forKey: bookmarkKey) else { return }

        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            selectedFolder = url
            statusTitle = isStale ? "Folder permission needs renewal" : "Folder access restored"
            statusDetail = isStale ? "Drop or choose the folder again before organizing it." : "Ready to organize \(url.lastPathComponent)."
        } catch {
            UserDefaults.standard.removeObject(forKey: bookmarkKey)
        }
    }

    private func setFailure(_ message: String) {
        statusTitle = "Could not organize folder"
        statusDetail = message
    }
}
