import Foundation
import CryptoKit

// Installs scraper definitions from the plugins repo — "point at my repo" —
// into the one folder the engine reads first (App Support/DVDtoMP4/scrapers).
// Data files only: a plugin is selectors and regexes, so installing one from
// the internet can misparse a page but can't run code. The source is "just a
// folder" on GitHub; the contents API lists it, raw URLs fetch it, and the
// listing's git blob sha doubles as the update check — no index file to
// maintain, no version numbers to forget to bump.

struct AvailablePlugin: Identifiable {
    var id: String { file }
    let file: String
    let downloadURL: URL
    /// Git blob sha from the listing — compared against the installed
    /// file's own blob sha to say "update available" without a version key.
    let sha: String
    let size: Int
    /// Decoded from the definition itself, for display.
    var name: String?
    var summary: String?
    var state: State

    enum State { case notInstalled, installed, updateAvailable }
}

enum PluginSourceError: LocalizedError {
    case notConfigured
    case badURL(String)
    case listingFailed(String)
    case invalidDefinition(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "No plugin source set. Point Settings › Metadata Plugins at your scrapers repo."
        case .badURL(let s):
            "Could not read \"\(s)\" as a GitHub repo or folder URL."
        case .listingFailed(let why):
            "Could not list the plugin folder: \(why)"
        case .invalidDefinition(let why):
            "Refused to install: \(why)"
        }
    }
}

final class ScraperPluginManager {
    static let shared = ScraperPluginManager()

    /// Where installs land: the engine's FIRST search path, so an installed
    /// plugin beats anything else with the same name.
    static var installFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DVDtoMP4/scrapers", isDirectory: true)
    }

    /// The GitHub contents-API URL for whatever shape the user pasted:
    /// "owner/repo", a repo URL, a /tree/branch/folder URL, or an api URL
    /// already. The folder defaults to "scrapers" because that is the
    /// convention this repo established.
    static func contentsAPI(from source: String) -> URL? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("api.github.com") { return URL(string: trimmed) }
        // Strip scheme + host; accept bare "owner/repo" too.
        var path = trimmed
        for prefix in ["https://", "http://"] where path.hasPrefix(prefix) {
            path = String(path.dropFirst(prefix.count))
        }
        if path.hasPrefix("github.com/") { path = String(path.dropFirst("github.com/".count)) }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let owner = parts[0], repo = parts[1]
        var api = "https://api.github.com/repos/\(owner)/\(repo)/contents/"
        if parts.count >= 4, parts[2] == "tree" {
            // github.com/o/r/tree/<branch>/<folder...>
            let branch = parts[3]
            let folder = parts.dropFirst(4).joined(separator: "/")
            api += (folder.isEmpty ? "scrapers" : folder) + "?ref=\(branch)"
        } else {
            api += "scrapers"
        }
        return URL(string: api)
    }

    /// The plugins the source folder offers, each with its installed state.
    /// Every definition is fetched and decoded so the list can show what a
    /// plugin IS — its name and its one-line summary — not just a filename.
    func available() async throws -> [AvailablePlugin] {
        guard let api = Self.contentsAPI(from: AppSettings.shared.pluginSource) else {
            throw AppSettings.shared.pluginSource.isEmpty
                ? PluginSourceError.notConfigured
                : PluginSourceError.badURL(AppSettings.shared.pluginSource)
        }
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw PluginSourceError.listingFailed(
                "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0) from \(api.host ?? "the API")")
        }
        struct Entry: Codable {
            let name: String
            let sha: String
            let size: Int
            let download_url: String?
            let type: String
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            throw PluginSourceError.listingFailed("the folder listing would not decode")
        }
        var plugins: [AvailablePlugin] = []
        for entry in entries where entry.type == "file"
            && ["json", "yml", "yaml"].contains((entry.name as NSString).pathExtension.lowercased())
            && entry.name != "index.json" {
            guard let download = entry.download_url.flatMap(URL.init(string:)) else { continue }
            var plugin = AvailablePlugin(file: entry.name, downloadURL: download,
                                         sha: entry.sha, size: entry.size,
                                         name: nil, summary: nil,
                                         state: installedState(file: entry.name, remoteSHA: entry.sha))
            // Small files; fetching each is what lets the list say what a
            // plugin is for. A fetch that fails still lists the file.
            if let (fileData, _) = try? await URLSession.shared.data(from: download),
               let definition = Self.decode(fileData, filename: entry.name).0 {
                plugin.name = definition.name
                plugin.summary = definition.summary
            }
            plugins.append(plugin)
        }
        return plugins.sorted { $0.file < $1.file }
    }

    /// Validate BEFORE landing: a definition that won't decode is refused
    /// with its reason, never written — a file that looks installed and does
    /// nothing is the failure this list exists to prevent.
    @discardableResult
    func install(_ plugin: AvailablePlugin) async throws -> String {
        let (data, response) = try await URLSession.shared.data(from: plugin.downloadURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
            throw PluginSourceError.listingFailed("download failed for \(plugin.file)")
        }
        let (definition, why) = Self.decode(data, filename: plugin.file)
        guard let definition else {
            throw PluginSourceError.invalidDefinition(why ?? "\(plugin.file) is not a scraper definition")
        }
        try FileManager.default.createDirectory(at: Self.installFolder,
                                                withIntermediateDirectories: true)
        try data.write(to: Self.installFolder.appendingPathComponent(plugin.file))
        ScraperEngine.shared.reload()
        return definition.name
    }

    func remove(file: String) throws {
        try FileManager.default.removeItem(at: Self.installFolder.appendingPathComponent(file))
        ScraperEngine.shared.reload()
    }

    /// What's in the install folder, with each file's decoded name.
    func installedFiles() -> [(file: String, name: String?)] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.installFolder, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { ["json", "yml", "yaml"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { file in
                let data = (try? Data(contentsOf: file)) ?? Data()
                return (file.lastPathComponent, Self.decode(data, filename: file.lastPathComponent).0?.name)
            }
    }

    private func installedState(file: String, remoteSHA: String) -> AvailablePlugin.State {
        let local = Self.installFolder.appendingPathComponent(file)
        guard let data = try? Data(contentsOf: local) else { return .notInstalled }
        return Self.blobSHA(of: data) == remoteSHA ? .installed : .updateAvailable
    }

    /// One decoder for both formats, shared with the engine's own loading.
    static func decode(_ data: Data, filename: String) -> (ScraperDefinition?, String?) {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ext == "json" {
            do {
                return (try JSONDecoder().decode(ScraperDefinition.self, from: data), nil)
            } catch {
                return (nil, "\(filename): \(error.localizedDescription)")
            }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return (nil, "\(filename) is not UTF-8 text")
        }
        return StashScraperImport.definition(fromYAML: text)
    }

    /// Git's blob sha: sha1("blob <len>\0" + content). It is what the
    /// contents API reports per file, so computing it locally answers
    /// "update available?" with no version bookkeeping at all.
    static func blobSHA(of data: Data) -> String {
        var blob = Data("blob \(data.count)\0".utf8)
        blob.append(data)
        return Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
extension ScraperPluginManager {
    static func selfTest() {
        // Every shape a person might paste resolves to the same API call.
        func api(_ s: String) -> String { contentsAPI(from: s)?.absoluteString ?? "nil" }
        assert(api("owner/repo") == "https://api.github.com/repos/owner/repo/contents/scrapers")
        assert(api("https://github.com/owner/repo")
               == "https://api.github.com/repos/owner/repo/contents/scrapers")
        assert(api("https://github.com/owner/repo/tree/main/scrapers")
               == "https://api.github.com/repos/owner/repo/contents/scrapers?ref=main")
        assert(api("https://github.com/owner/repo/tree/dev/plugins/defs")
               == "https://api.github.com/repos/owner/repo/contents/plugins/defs?ref=dev")
        assert(api("https://api.github.com/repos/o/r/contents/x")
               == "https://api.github.com/repos/o/r/contents/x", "an API URL passes through")
        assert(contentsAPI(from: "") == nil && contentsAPI(from: "junk") == nil)

        // The blob sha must match git's own or every installed plugin would
        // read as an update forever. `git hash-object` of "hello" is the
        // pinned value.
        assert(blobSHA(of: Data("hello".utf8)) == "b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0",
               blobSHA(of: Data("hello".utf8)))

        // A refused definition never lands.
        let (bad, why) = decode(Data("not json".utf8), filename: "x.json")
        assert(bad == nil && why != nil, "an undecodable plugin must carry its reason")
    }
}
#endif
