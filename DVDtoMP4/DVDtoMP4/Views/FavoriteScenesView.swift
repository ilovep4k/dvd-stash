import SwiftUI

// The favourites shelf: scenes, from everywhere, with no library around them.
//
// A grid of scenes rather than a filtered library, because a favourite is not
// a fact about a DVD — it cuts across all of them, and the sidebar's job (which
// disc is this) is exactly the question you are not asking here.
//
// A sheet for now. It wants to be a pane eventually; a sheet is how to find out
// what it should contain before spending a layout on it.
struct FavoriteScenesView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss

    @State private var items: [FavoriteScenes.Item] = []
    @State private var page = 0
    @State private var loading = true

    /// Card width. Four across at the sheet's ideal width, which is what makes
    /// this read as a shelf rather than as a list with pictures.
    private static let cardWidth: CGFloat = 240

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loading {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Reading the library…").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView {
                    Label("No favourites yet", systemImage: "heart")
                } description: {
                    Text("Heart a scene, or star a performer — every scene they are in lands here.")
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cardWidth), spacing: 14)],
                              spacing: 14) {
                        ForEach(FavoriteScenes.page(items, index: page)) { item in
                            card(item)
                        }
                    }
                    .padding(16)
                }
                if FavoriteScenes.pageCount(items.count) > 1 { pager }
            }
        }
        .frame(minWidth: 720, idealWidth: 1080, minHeight: 480, idealHeight: 760)
        .task {
            #if DEBUG
            FavoriteScenes.selfTest()
            #endif
            await load()
        }
    }

    private var header: some View {
        HStack {
            Label("Favourite Scenes", systemImage: "heart.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            if !loading {
                Text("\(items.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(16)
    }

    private var pager: some View {
        HStack(spacing: 12) {
            Button {
                page = max(0, page - 1)
            } label: {
                Label("Previous", systemImage: "chevron.left")
            }
            .disabled(page == 0)
            Text("Page \(page + 1) of \(FavoriteScenes.pageCount(items.count))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                page = min(FavoriteScenes.pageCount(items.count) - 1, page + 1)
            } label: {
                Label("Next", systemImage: "chevron.right")
            }
            .disabled(page >= FavoriteScenes.pageCount(items.count) - 1)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func card(_ item: FavoriteScenes.Item) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottomTrailing) {
                poster(item)
                    .frame(height: Self.cardWidth * 9 / 16)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                Image(systemName: item.starred ? "heart.fill" : "person.fill")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(6)
                    .help(item.starred ? "Hearted"
                                       : "In here because \(item.via ?? "a favourite") is in it")
            }
            Text(item.name)
                .font(.callout)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(item.projectTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture { open(item) }
        .contextMenu {
            Button("Play") { viewModel.previewFile = item.file }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.file])
            }
        }
    }

    /// A still if one has been generated, else the film's cover. Deliberately
    /// never GENERATES: thirty cards would be thirty ffmpeg runs against the
    /// NAS for a page you might scroll straight past.
    @ViewBuilder
    private func poster(_ item: FavoriteScenes.Item) -> some View {
        if let still = SceneStills.loadedFrames(for: item.file).compactMap({ $0 }).first {
            Image(nsImage: still)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .libraryBlur(width: Self.cardWidth)
        } else if let project = viewModel.projects.first(where: { $0.folderURL == item.projectFolder }),
                  let cover = project.coverFront,
                  let image = CoverThumbs.thumbnail(for: cover, maxPixel: 320) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .libraryBlur(width: Self.cardWidth)
        } else {
            Image(systemName: "film")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func open(_ item: FavoriteScenes.Item) {
        guard let project = viewModel.projects.first(where: { $0.folderURL == item.projectFolder })
        else { return }
        dismiss()
        viewModel.openSceneDetails(item.file, in: project)
    }

    private func load() async {
        let projects = viewModel.projects
        let favorites = Array(PerformerStore.shared.preferredLowercased)
        // Off the main thread: the starred lookup opens a scenes.json per
        // project, and most of those are misses against a NAS.
        let found = await Task.detached(priority: .userInitiated) {
            FavoriteScenes.gather(projects: projects, favorites: favorites) {
                SceneStore.favourites(project: $0)
            }
        }.value
        items = found
        page = 0
        loading = false
    }
}
