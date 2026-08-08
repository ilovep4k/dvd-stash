import Foundation
import CryptoKit

// MetadataFetcher: fetches movie pages and title searches, and hands every
// byte to whichever installed scraper definition claims the host. No AI, no
// API key — and since the strip, no site knowledge either: a fetcher that
// can name a site is a fetcher that has to ship knowing it.

enum MetadataFetchError: LocalizedError {
    case fetchFailed(String)
    case parseFailed(String)
    /// No installed definition claims this host / can search at all.
    case noPlugin(String)

    var errorDescription: String? {
        switch self {
        case .fetchFailed(let msg):
            "Failed to fetch the page: \(msg)"
        case .parseFailed(let msg):
            "Failed to read the page: \(msg)"
        case .noPlugin(let what):
            "No installed metadata plugin \(what). Install one in Settings › Metadata Plugins."
        }
    }
}

actor MetadataFetcher {

    /// Fetch a movie page and scrape metadata from its HTML. Movie pages
    /// barely change — cached on disk for 30 days so backfills and
    /// re-imports never refetch (fewer requests = fewer bot flags).
    func fetchMetadata(from url: URL) async throws -> MovieMetadata {
        guard ScraperEngine.shared.definition(for: url) != nil else {
            throw MetadataFetchError.noPlugin("claims \(url.host ?? url.absoluteString)")
        }
        let html: String
        if let cached = ScrapedPageCache.read(url) {
            html = cached
        } else {
            // A movie page isn't a movie page until its <h1> is there.
            html = try await fetchHTML(from: url) { page in
                page.range(of: #"<h1[^>]*>"#, options: .regularExpression) != nil
            }
            ScrapedPageCache.write(url, html)
        }
        guard let scraped = try ScraperEngine.shared.parseMovie(html: html, url: url),
              !scraped.title.isEmpty else {
            throw MetadataFetchError.parseFailed(
                "the definition matched \(url.host ?? "the page") but read no title from it")
        }
        return scraped
    }

    /// Search the credits site by movie title and scrape the candidate rows.
    func search(title: String) async throws -> [ScraperSearchResult] {
        guard let definition = ScraperEngine.shared.creditsDefinition,
              let spec = definition.search,
              let url = ScraperEngine.searchURL(for: title, definition: definition) else {
            throw MetadataFetchError.noPlugin("can search for titles")
        }
        // Wait for the results page to actually BE a results page. Without a
        // readiness test, "still loading" and "no such film" look identical.
        let html = try await fetchHTML(from: url) { ScraperEngine.searchIsReady($0, spec: spec) }
        return ScraperEngine.shared.parseSearch(html: html, definition: definition, base: url)
    }

    // MARK: - Fetch

    private func fetchHTML(from url: URL,
                           until ready: (@Sendable (String) -> Bool)? = nil) async throws -> String {
        // Default transport: the persistent hidden browser session — real
        // fingerprint, stored challenge cookies, polite pacing. The direct
        // URLSession path below survives as the opt-out.
        if AppSettings.shared.iafdBrowserFetch {
            return try await BrowserSession.shared.fetchHTML(from: url, until: ready)
        }
        var request = URLRequest(url: url)
        // Browser-like headers: challenge-gated sites 403 obviously
        // non-browser clients.
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw MetadataFetchError.fetchFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }

        // Some sites serve ISO-8859-1 on older pages; try UTF-8 first.
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw MetadataFetchError.fetchFailed("Could not decode page text")
        }
        return html
    }
}

/// 30-day disk cache for scraped movie pages. Challenge pages and stubs are
/// never cached.
enum ScrapedPageCache {
    /// With the library. It IS a cache, but one whose misses cost a
    /// challenge-gated round trip — an SMB read beats that every time, and a
    /// second machine inherits the pages instead of re-earning them.
    private static var dir: URL {
        if let shared = LibraryStore.scrapedPages { return shared }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let base = support.appendingPathComponent("DVDtoMP4/page-cache", isDirectory: true)
        // The folder used to be named for one site; adopt it rather than
        // making every cached page re-earn its fetch.
        let legacy = support.appendingPathComponent("DVDtoMP4/iafd-cache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: base.path),
           FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.moveItem(at: legacy, to: base)
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private static func file(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(digest).html")
    }

    static func read(_ url: URL) -> String? {
        let path = file(for: url)
        guard let modified = (try? path.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(modified) < 30 * 24 * 3600,
              let html = try? String(contentsOf: path, encoding: .utf8) else { return nil }
        return html
    }

    static func write(_ url: URL, _ html: String) {
        guard html.utf8.count > 2000, !BrowserSession.looksLikeChallenge(html) else { return }
        try? html.write(to: file(for: url), atomically: true, encoding: .utf8)
    }
}
