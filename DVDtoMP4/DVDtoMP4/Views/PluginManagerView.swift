import SwiftUI

/// The plugin manager: point at a repo folder, see what it offers, install
/// what you want. Lives in Settings › Metadata Plugins and inside the
/// first-run welcome sheet — one view, so the two can't drift.
struct PluginManagerView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    /// The welcome sheet hides the installed-files housekeeping.
    var compact = false

    @State private var source = AppSettings.shared.pluginSource
    @State private var availablePlugins: [AvailablePlugin] = []
    @State private var installed: [(file: String, name: String?)] = []
    @State private var status: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Plugins repo — owner/repo or a github.com folder URL",
                          text: $source)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { saveSourceAndBrowse() }
                Button(busy ? "Loading…" : "Browse") { saveSourceAndBrowse() }
                    .disabled(busy || source.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !compact {
                if installed.isEmpty {
                    Text("No metadata plugins installed. The app ships empty — every site "
                         + "it can read comes from a plugin you chose.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(installed, id: \.file) { entry in
                        HStack {
                            Image(systemName: "puzzlepiece.extension")
                                .foregroundStyle(.secondary)
                            Text(entry.name ?? entry.file)
                            Text(entry.file)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Button("Remove") { remove(entry.file) }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                        }
                    }
                }
                // A file that loaded from ANYWHERE counts; a file that was
                // present and refused must say why, or it looks installed
                // and does nothing.
                let loaded = ScraperEngine.shared.definitions().count
                if loaded > installed.count {
                    Text("\(loaded) definition(s) loaded in total, including the dev checkout.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                ForEach(ScraperEngine.shared.skippedDefinitions, id: \.file) { skipped in
                    Label("\(skipped.file): \(skipped.reason)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            ForEach($availablePlugins) { $plugin in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(plugin.name ?? plugin.file)
                        if let summary = plugin.summary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    switch plugin.state {
                    case .installed:
                        Label("Installed", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    case .updateAvailable:
                        Button("Update") { install($plugin) }
                            .disabled(busy)
                    case .notInstalled:
                        Button("Install") { install($plugin) }
                            .disabled(busy)
                    }
                }
            }
            if let status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { installed = ScraperPluginManager.shared.installedFiles() }
    }

    private func saveSourceAndBrowse() {
        AppSettings.shared.pluginSource = source
        busy = true
        status = "Reading the plugin folder…"
        Task {
            do {
                availablePlugins = try await ScraperPluginManager.shared.available()
                status = availablePlugins.isEmpty
                    ? "The folder lists no definitions."
                    : nil
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }

    private func install(_ plugin: Binding<AvailablePlugin>) {
        busy = true
        Task {
            do {
                let name = try await ScraperPluginManager.shared.install(plugin.wrappedValue)
                plugin.wrappedValue.state = .installed
                status = "\(name) installed."
                installed = ScraperPluginManager.shared.installedFiles()
                viewModel.log("Plugin installed: \(name) (\(plugin.wrappedValue.file))")
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }

    private func remove(_ file: String) {
        do {
            try ScraperPluginManager.shared.remove(file: file)
            installed = ScraperPluginManager.shared.installedFiles()
            // The list on screen still knows this file; its button flips
            // back to Install without another network round trip.
            if let index = availablePlugins.firstIndex(where: { $0.file == file }) {
                availablePlugins[index].state = .notInstalled
            }
            viewModel.log("Plugin removed: \(file)")
        } catch {
            status = error.localizedDescription
        }
    }
}
