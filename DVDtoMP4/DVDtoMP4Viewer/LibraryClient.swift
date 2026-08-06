import Foundation
import Observation

// The phone's whole understanding of the library: whatever /library said.
//
// These types mirror LibraryServer.serveLibrary's JSON and nothing else. The
// phone deliberately does NOT know about metadata.md, the five disc layouts,
// cover-variant naming or gender pooling — the Mac has already answered all of
// that. One parser, not two that drift.

struct RemoteScene: Decodable, Identifiable, Hashable {
    let name: String
    let path: String
    let bytes: Int
    var id: String { path }
}

struct RemoteProject: Decodable, Identifiable, Hashable {
    let title: String
    let folder: String
    let year: Int
    let studio: String
    let cast: [String]
    let cover: String
    let scenes: [RemoteScene]

    var id: String { folder }
    var subtitle: String {
        [year > 0 ? String(year) : nil, studio.isEmpty ? nil : studio]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

private struct LibraryPayload: Decodable { let projects: [RemoteProject] }

@Observable
final class LibraryClient {
    var host: String { didSet { UserDefaults.standard.set(host, forKey: "host") } }
    var port: Int { didSet { UserDefaults.standard.set(port, forKey: "port") } }
    var token: String { didSet { UserDefaults.standard.set(token, forKey: "token") } }

    var projects: [RemoteProject] = []
    var isLoading = false
    var error: String?
    var search = ""

    var isConfigured: Bool { !host.isEmpty && !token.isEmpty }

    var visible: [RemoteProject] {
        let term = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !term.isEmpty else { return projects }
        return projects.filter {
            $0.title.lowercased().contains(term)
                || $0.studio.lowercased().contains(term)
                || $0.cast.contains { $0.lowercased().contains(term) }
        }
    }

    init() {
        host = UserDefaults.standard.string(forKey: "host") ?? ""
        port = UserDefaults.standard.object(forKey: "port") as? Int ?? 8971
        token = UserDefaults.standard.string(forKey: "token") ?? ""
        #if DEBUG
        Self.selfTest()
        #endif
    }

    // MARK: - URLs

    /// Everything after "?" is percent-encoded. The server splits its query on
    /// "?", "&" and "=", so a scene called "Q&A = Fun.mp4" would be shredded
    /// into the wrong route if we handed those through raw.
    private static let queryAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func escape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? ""
    }

    func url(_ route: String, path: String? = nil) -> URL? {
        var string = "http://\(host):\(port)\(route)?token=\(Self.escape(token))"
        if let path { string += "&path=\(Self.escape(path))" }
        return URL(string: string)
    }

    // MARK: - Fetch

    @MainActor
    func reload() async {
        guard isConfigured, let url = url("/library") else {
            error = "Enter the Mac's address and token first."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                // 401 is the one worth naming: it means we reached the Mac and
                // the token is wrong, which is a completely different fix from
                // "can't see the Mac at all".
                error = code == 401
                    ? "The Mac rejected the token — check Settings › Remote Library."
                    : "The Mac answered \(code)."
                return
            }
            projects = try JSONDecoder().decode(LibraryPayload.self, from: data).projects
            error = projects.isEmpty ? "Connected, but the library came back empty." : nil
        } catch {
            self.error = "Can't reach \(host):\(port) — is the Mac awake with DVD Stash running?"
        }
    }

    #if DEBUG
    /// The escaping is the only real logic here, and it fails in a way that
    /// looks like a server bug (404 on a file that plainly exists), so it gets
    /// the one check.
    private static func selfTest() {
        let nasty = "Q&A = Fun/Scene 1 (2006) 100%.mp4"
        let escaped = escape(nasty)
        for separator in ["&", "=", "?", "/", " "] {
            assert(!escaped.contains(separator),
                   "query separator \(separator) must not survive escaping")
        }
        assert(escaped.removingPercentEncoding == nasty, "escaping must round-trip")
    }
    #endif
}
