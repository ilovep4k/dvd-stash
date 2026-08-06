import AVKit
import SwiftUI

// MARK: - Pairing

/// Address + token, typed once. Both are shown on the Mac in
/// Settings › Remote Library, IP included, so there is nothing to look up.
struct ConnectView: View {
    @Environment(LibraryClient.self) private var client

    var body: some View {
        @Bindable var client = client
        Form {
            Section("Mac") {
                TextField("10.0.0.x", text: $client.host)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Port", value: $client.port, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                TextField("Token", text: $client.token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
            }
            Section {
                Button("Connect") {
                    Task { await client.reload() }
                }
                .disabled(!client.isConfigured || client.isLoading)
            } footer: {
                Text("On the Mac: DVD Stash › Settings › Remote Library. "
                     + "The Mac must be awake with the app running.")
            }
            if let error = client.error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
    }
}

// MARK: - Library

struct LibraryGridView: View {
    @Environment(LibraryClient.self) private var client

    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 16)]

    var body: some View {
        @Bindable var client = client
        ScrollView {
            if let error = client.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(client.visible) { project in
                    NavigationLink(value: project) {
                        ProjectTile(project: project)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .searchable(text: $client.search, prompt: "Title, studio, or cast")
        .refreshable { await client.reload() }
        .overlay {
            if client.isLoading && client.projects.isEmpty { ProgressView() }
        }
        .navigationDestination(for: RemoteProject.self) { ProjectView(project: $0) }
    }
}

struct ProjectTile: View {
    @Environment(LibraryClient.self) private var client
    let project: RemoteProject

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Rectangle().fill(.quaternary)
                if !project.cover.isEmpty, let url = client.url("/cover", path: project.cover) {
                    AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
                        ProgressView()
                    }
                } else {
                    Image(systemName: "opticaldisc")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
            .aspectRatio(0.72, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            // A title with no MP4s is a disc that has been catalogued but never
            // encoded. Saying so beats a tile that just does nothing when tapped.
            .overlay(alignment: .bottomTrailing) {
                if project.scenes.isEmpty {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.white, .orange)
                        .padding(6)
                }
            }

            Text(project.title).font(.caption).lineLimit(2)
            Text(project.scenes.isEmpty ? "No MP4s yet" : "\(project.scenes.count) scene\(project.scenes.count == 1 ? "" : "s")")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - One title

struct ProjectView: View {
    @Environment(LibraryClient.self) private var client
    let project: RemoteProject

    var body: some View {
        List {
            Section {
                if !project.cover.isEmpty, let url = client.url("/cover", path: project.cover) {
                    AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: {
                        ProgressView()
                    }
                    .frame(maxWidth: .infinity)
                }
                if !project.subtitle.isEmpty {
                    LabeledContent("Released", value: project.subtitle)
                }
                if !project.cast.isEmpty {
                    LabeledContent("Cast", value: project.cast.joined(separator: ", "))
                }
            }

            Section("Scenes") {
                if project.scenes.isEmpty {
                    Text("This disc hasn't been encoded to MP4 yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(project.scenes) { scene in
                    NavigationLink {
                        PlayerView(scene: scene)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scene.name).lineLimit(2)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(scene.bytes),
                                                           countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(project.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PlayerView: View {
    @Environment(LibraryClient.self) private var client
    let scene: RemoteScene

    var body: some View {
        Group {
            if let url = client.url("/video", path: scene.path) {
                // AVPlayer streams it with Range requests, which LibraryServer
                // answers 4 MB at a time — nothing is downloaded up front.
                VideoPlayer(player: AVPlayer(url: url))
            } else {
                Text("Bad video URL").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(scene.name)
        .navigationBarTitleDisplayMode(.inline)
        .ignoresSafeArea(edges: .bottom)
    }
}
