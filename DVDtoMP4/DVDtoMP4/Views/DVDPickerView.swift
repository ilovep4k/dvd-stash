import SwiftUI

// The front door: choosing a DVD happens here, not in a sidebar. Opens on
// launch and on ⌘1, shows the library two-up with posters big enough to
// recognise, and carries the same search / filter / sort controls the
// sidebar had (they share ConversionViewModel.libraryProjects, so the two
// can never disagree about what a filter matches).
//
// Collections aren't grouped here — the picker is a flat, searchable wall of
// covers on purpose.
struct DVDPickerView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @AppStorage("libraryFilter") private var filterRaw = LibraryFilter.all.rawValue
    @AppStorage("librarySort") private var sortRaw = LibrarySort.name.rawValue
    @FocusState private var searchFocused: Bool

    private var filter: LibraryFilter { LibraryFilter(rawValue: filterRaw) ?? .all }
    private var sort: LibrarySort { LibrarySort(rawValue: sortRaw) ?? .name }
    private var results: [DVDProject] { viewModel.libraryProjects(filter: filter, sort: sort) }

    var body: some View {
        @Bindable var vm = viewModel

        VStack(spacing: 0) {
            header(search: $vm.librarySearch)
            Divider()
            if results.isEmpty {
                ContentUnavailableView("No DVDs match",
                                       systemImage: "opticaldisc",
                                       description: Text(viewModel.librarySearch.isEmpty
                                                         ? "This library looks empty."
                                                         : "Nothing matches \"\(viewModel.librarySearch)\"."))
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 2),
                              spacing: 14) {
                        ForEach(results) { project in
                            card(project)
                        }
                    }
                    .padding(14)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 720, idealWidth: 860, minHeight: 520, idealHeight: 720)
        .onAppear { searchFocused = true }
    }

    // MARK: - Chrome

    private func header(search: Binding<String>) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text("Choose a DVD")
                    .font(.title2.bold())
                Spacer()
                Button {
                    viewModel.showDVDPicker = false
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help("Close (Esc)")
            }

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Title, performer, 60fps, interlaced…", text: search)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                if !viewModel.librarySearch.isEmpty {
                    Button { viewModel.librarySearch = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 8) {
                Picker("", selection: $filterRaw) {
                    Text("All").tag(LibraryFilter.all.rawValue)
                    Text("Organized").tag(LibraryFilter.organized.rawValue)
                    Text("To Do").tag(LibraryFilter.unorganized.rawValue)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
                Menu {
                    Picker("Sort", selection: $sortRaw) {
                        ForEach(LibrarySort.allCases, id: \.rawValue) { option in
                            Text(option.label).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(sort.label, systemImage: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
                Text("\(results.count) of \(viewModel.projects.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.loadLibrary(forceRescan: true)
            } label: {
                Label("Rescan Library", systemImage: "arrow.clockwise")
            }
            .disabled(viewModel.isLoadingLibrary)
            if !viewModel.jobs.isEmpty {
                Button {
                    // The job queue lost its sidebar home; this is the way in.
                    if let job = viewModel.jobs.first {
                        viewModel.sidebarSelection = .job(job.id)
                        viewModel.showDVDPicker = false
                    }
                } label: {
                    Label("Jobs (\(viewModel.jobs.count))", systemImage: "list.bullet.rectangle")
                }
            }
            Spacer()
            Text("⌘1 reopens this")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
    }

    // MARK: - Card

    private func card(_ project: DVDProject) -> some View {
        Button {
            viewModel.sidebarSelection = .project(project.id)
            viewModel.showDVDPicker = false
        } label: {
            HStack(alignment: .top, spacing: 12) {
                CoverThumbView(url: project.coverFront, width: 108, height: 152)
                VStack(alignment: .leading, spacing: 5) {
                    Text(project.year.map { "\(project.title) (\($0))" } ?? project.title)
                        .font(.headline)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                    if !project.performers.isEmpty {
                        Text(project.performers.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 5) {
                        badge(project.sourceBadge)
                        if let fps = project.fpsClass {
                            badge(fps, tint: fps == "60fps" ? .green : nil)
                        }
                        if project.isOrganized { badge("Organized", tint: .green) }
                    }
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help(project.folderURL.lastPathComponent)
    }

    private func badge(_ text: String, tint: Color? = nil) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(tint.map { AnyShapeStyle($0.opacity(0.2)) } ?? AnyShapeStyle(.quaternary),
                        in: Capsule())
    }
}
