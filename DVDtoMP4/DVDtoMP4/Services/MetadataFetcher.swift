import Foundation
import CryptoKit

// MetadataFetcher: Scrapes IAFD directly — no AI, no API key.
//
// Parsing is anchored to stable, semantic markers in IAFD's markup (verified
// against live/archived captures of the current Bootstrap-era site):
// - Search results: <table id="titleresult"> rows of title.rme links + year
// - Movie page: <h1>Title (Year)</h1>, bioheading/biodata pairs,
//   castbox anchors carrying /gender=f/ in the perfid URL,
//   and "Scene Breakdowns" <li> entries ("Scene 1. Name, Name").

enum MetadataFetchError: LocalizedError {
    case fetchFailed(String)
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .fetchFailed(let msg):
            "Failed to fetch IAFD page: \(msg)"
        case .parseFailed(let msg):
            "Failed to parse IAFD data: \(msg)"
        }
    }
}

actor MetadataFetcher {

    /// Fetch an IAFD movie page and scrape metadata from its HTML. Movie
    /// pages barely change — cached on disk for 30 days so backfills and
    /// re-imports never refetch (fewer requests = fewer bot flags).
    func fetchMetadata(from url: URL) async throws -> MovieMetadata {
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

        // A declarative definition from scrapers/ wins when one claims this
        // host and actually produces something — site knowledge belongs in
        // data, not Swift. The hand-written parser below stays as the
        // fallback so a missing or broken definition can't break imports.
        if let scraped = try? ScraperEngine.shared.parseMovie(html: html, url: url),
           !scraped.title.isEmpty, !scraped.allPerformers.isEmpty || !scraped.scenes.isEmpty {
            return scraped
        }

        guard let head = firstMatch(#"<h1[^>]*>(.*?)\s*\((\d{4})\)\s*</h1>"#, in: html),
              let year = Int(head.1)
        else { throw MetadataFetchError.parseFailed("No title heading found — is this a movie page?") }
        let title = decodeEntities(stripTags(head.0))

        // "Distributor" biodata; fall back to "Studio"
        let studio = ["Distributor", "Studio"].compactMap { label -> String? in
            guard let m = firstMatch(#"<p class="bioheading">\#(label)</p>\s*<p class="biodata">(.*?)</p>"#, in: html) else { return nil }
            let s = decodeEntities(stripTags(m.0))
            return s.isEmpty ? nil : s
        }.first

        // Full credited cast — everyone is kept (hidden in metadata.md) so
        // the Scene Ripper can offer any credited name. Modern pages link
        // person.rme/id=UUID with NO gender in the URL, so the only marker
        // left is the headshot filename: gender=f/_f_ female, gender=m/_m_
        // male — and plenty of headshots carry NEITHER ("JohnSmith101.jpg",
        // "MrDoe.jpg", "janedoe.jpg"). Those are unknown, not female:
        // reading them as female is what put two men in the cast list.
        // Unknowns get settled by the scene breakdown below.
        let performersArea = firstMatch(#"<h3>Performers</h3>(.*?)(?:id="sceneinfo"|<div class="panel panel-default")"#, in: html)?.0 ?? html
        var cast: [Performer] = []
        var unknownGender: Set<String> = []
        for boxMatch in allMatches(#"<div\s+class="castbox"(.*?)</div>"#, in: performersArea) {
            let box = boxMatch.0
            let male = box.range(of: #"gender=m"#, options: [.regularExpression, .caseInsensitive]) != nil
                || box.range(of: #"src="[^"]*_m_"#, options: [.regularExpression, .caseInsensitive]) != nil
            let markedFemale = box.range(of: #"gender=f"#, options: [.regularExpression, .caseInsensitive]) != nil
                || box.range(of: #"src="[^"]*_f_"#, options: [.regularExpression, .caseInsensitive]) != nil
            guard let nameMatch = firstMatch(#"<a[^>]*>.*?<br\s*/?>\s*([^<]+)</a>"#, in: box) else { continue }
            let name = decodeEntities(nameMatch.0).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !cast.contains(where: { $0.name == name }) else { continue }
            let headshot = firstMatch(#"<img class="headshot" src="([^"]+)""#, in: box)?.0
            // The link the gender sniff above was reading and discarding.
            let person = firstMatch(#"href="([^"]*person\.rme[^"]*)""#, in: box)?.0
            if !male && !markedFemale { unknownGender.insert(name) }
            cast.append(Performer(name: name, female: !male, headshot: headshot,
                                  iafd: person.map(absoluteIAFD)))
        }
        // Ancient pages without castbox divs: fall back to gender-tagged anchors.
        if cast.isEmpty {
            for match in allMatches(#"<a href="[^"]*gender=([fm])[^"]*">.*?<br>\s*([^<]+)</a>"#, in: html) {
                let name = decodeEntities(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !cast.contains(where: { $0.name == name }) else { continue }
                cast.append(Performer(name: name, female: match.0 == "f"))
            }
        }

        // Scene breakdowns. Modern pages use a #sceneinfo TABLE:
        //   <tr><td>Scene 1</td><td colspan="3">Jane Smith, John Doe…</td></tr>
        //
        // A scene can have SEVERAL women in it, and this used to keep exactly
        // one — "the page gives no reliable way to tell multiples apart", which
        // was never true: the cast list says who is female, so every name it
        // confirms is a woman in that scene. Keeping the first one threw away
        // the rest, so "Jane, Mary Smith, John Doe-Lee" became a scene
        // belonging to Jane and Mary Smith appeared in no scene at all.
        //
        // `femalePerformer` stays the LEAD, because a great deal already reads
        // it as "the one name" — it is just no longer the only one recorded.
        func sceneFrom(number: String, names rawNames: String) -> SceneCredit? {
            guard let number = Int(number) else { return nil }
            let names = decodeEntities(stripTags(rawNames)).split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            // Drop who we KNOW is male, rather than keeping only who we know
            // is female. The metadata.md reader already works this way, and
            // the two disagreeing meant a name credited in a scene row but
            // missing from the cast list was dropped when freshly scraped and
            // kept when re-read from the file — the same disc, two casts.
            let males = Set(cast.filter { !$0.female }.map { $0.name })
            let women = names.filter { !males.contains($0) }
            // No cast list to check against — take the first credit and record
            // the row as written, rather than guessing at the rest.
            let lead = women.first ?? names.first ?? ""
            return SceneCredit(number: number, femalePerformer: lead,
                               detail: names.joined(separator: ", "),
                               performers: women.isEmpty ? nil : women)
        }

        var scenes: [SceneCredit] = []
        if let tableBody = firstMatch(#"id="sceneinfo"[\s\S]*?<tbody>([\s\S]*?)</tbody>"#, in: html) {
            scenes = allMatches(#"<td[^>]*>\s*Scene\s*(\d+)\s*</td>\s*<td[^>]*>([\s\S]*?)</td>"#, in: tableBody.0)
                .compactMap { sceneFrom(number: $0.0, names: $0.1) }
        }
        if scenes.isEmpty {
            // Older pages: <li>Scene 1. Jane Doe, John Smith</li>
            scenes = allMatches(#"<li[^>]*>\s*Scene\s*(\d+)[.:]?\s*([^<]*)</li>"#, in: html)
                .compactMap { sceneFrom(number: $0.0, names: $0.1) }
        }

        // Settle the unmarked performers: IAFD credits the woman first in each
        // scene, so anyone leading a scene breakdown is female. Whoever is
        // still unmarked after that had no evidence either way — call them
        // male so they stay out of the cast list. They remain in the hidden
        // all-performers line, so the Scene Ripper still offers every name.
        let sceneLeads = Set(scenes.map(\.femalePerformer))
        let settled = cast.map { performer -> Performer in
            guard unknownGender.contains(performer.name) else { return performer }
            return Performer(name: performer.name,
                                 female: sceneLeads.contains(performer.name),
                                 headshot: performer.headshot,
                                 iafd: performer.iafd)
        }
        // Keep the person links library-wide, here rather than at each caller.
        // This is the only code that ever sees them — metadata.md's hidden
        // cast line carries names and gender, not URLs — so noting them
        // anywhere else would be noting nil.
        PerformerStore.shared.noteIAFDLinks(
            settled.compactMap { p in p.iafd.map { (p.name, $0) } })
        return MovieMetadata(title: title, year: year, studio: studio, scenes: scenes,
                            allPerformers: settled, sourceURL: url.absoluteString)
    }

    /// Search the credits site by movie title and scrape the candidate rows.
    func search(title: String) async throws -> [ScraperSearchResult] {
        #if DEBUG
        _ = Self.selfTest
        #endif
        // A definition that can search wins, as with parseMovie: site
        // knowledge belongs in data, not Swift. The hand-written path below
        // survives as the fallback until the strip removes it.
        if let definition = ScraperEngine.shared.creditsDefinition,
           let spec = definition.search,
           let url = ScraperEngine.searchURL(for: title, definition: definition) {
            let html = try await fetchHTML(from: url) { ScraperEngine.searchIsReady($0, spec: spec) }
            return ScraperEngine.shared.parseSearch(html: html, definition: definition, base: url)
        }
        let encoded = Self.searchQuery(for: title)
        guard let url = URL(string: "https://www.iafd.com/results.asp?searchtype=comprehensive&searchstring=\(encoded)") else {
            throw MetadataFetchError.fetchFailed("Invalid search URL")
        }
        // Wait for the results page to actually BE a results page. Without a
        // readiness test, "still loading" and "no such film" look identical.
        let html = try await fetchHTML(from: url, until: Self.searchIsReady)
        return Self.parseSearchResults(html)
    }

    /// What to actually send to IAFD for a title.
    ///
    /// Punctuation is REMOVED, not escaped. IAFD's search treats it as part of
    /// the term rather than as something to ignore, so percent-encoding it —
    /// which is exactly what a correct URL builder does — preserves the zero
    /// results. Every rule here was measured against the live site:
    ///
    ///   "Games, Gags, and Giggles"  0 hits · without commas   11
    ///   "Atlas Rising!"                0 hits · "Atlas Rising"    1
    ///   "Bramble & Vine 5"            0 hits · "Bramble and Vine 5"  1
    ///
    /// The ampersand is SPELLED OUT, not dropped: "Salt Pepper 5" also returns
    /// nothing, because IAFD's own title for it is "Salt and Pepper 5".
    ///
    /// Apostrophes and hyphens are left alone. They sit inside words rather
    /// than between them, and nothing measured says removing them helps.
    ///
    /// Query delimiters (=, +, ?) go for a different reason: left unescaped by
    /// .urlQueryAllowed they would split the URL itself.
    static func searchQuery(for title: String) -> String {
        let keep = CharacterSet.alphanumerics
            .union(.whitespaces)
            .union(CharacterSet(charactersIn: "'-"))
        let spelled = title.replacingOccurrences(of: "&", with: " and ")
        let cleaned = String(spelled.unicodeScalars.map { keep.contains($0) ? Character($0) : " " })
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?;,")
        return cleaned.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleaned
    }

    /// Has the search finished rendering? The heading is on the page whether
    /// or not anything matched, so it separates "still loading" from an answer
    /// — and the answer itself is then just "is there a results table".
    static func searchIsReady(_ html: String) -> Bool {
        html.range(of: "comprehensive search results", options: .caseInsensitive) != nil
            || html.contains(#"id="titleresult""#)
    }

    /// Rows out of the results table.
    ///
    /// Written against BOTH shapes of the same page, which is the whole
    /// reason this was broken: IAFD renders the rows server-side as plain
    /// `<td><a …>`, then DataTables decorates the sorted column in the browser
    /// as `<td class="sorting_1">`. The old pattern required a bare `<td>`, so
    /// it matched the raw HTML a URLSession fetch returned and matched NOTHING
    /// once the transport became a real browser handing back the live DOM.
    /// Every search then reported zero results — including Sample Movie 9, which
    /// has exactly one and matches perfectly by hand.
    ///
    /// So it parses row by row and asks only for what is actually stable: a
    /// link to title.rme, and a four-digit year in a later cell.
    static func parseSearchResults(_ html: String) -> [ScraperSearchResult] {
        // No table at all is a genuine miss — the heading is there, the table
        // is not. That is IAFD's way of saying nothing matched.
        guard let tableStart = html.range(of: #"id="titleresult""#) else { return [] }
        let afterTable = String(html[tableStart.upperBound...])
        let tableHTML = afterTable.range(of: "</table>")
            .map { String(afterTable[..<$0.lowerBound]) } ?? afterTable

        var results: [ScraperSearchResult] = []
        for row in tableHTML.components(separatedBy: "<tr").dropFirst() {
            guard let link = row.range(of: #"href="([^"]*title\.rme[^"]*)""#, options: .regularExpression)
            else { continue }
            let href = String(row[link]).replacingOccurrences(of: #"^href=""#, with: "",
                                                              options: .regularExpression)
                .replacingOccurrences(of: "\"", with: "")
            // The anchor's own text is the title.
            guard let anchor = row.range(of: #"<a[^>]*title\.rme[^>]*>([^<]*)</a>"#,
                                         options: .regularExpression) else { continue }
            let title = String(row[anchor])
                .replacingOccurrences(of: #"^<a[^>]*>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "</a>", with: "")
            // Year lives in a later cell; take the first standalone 4-digit one.
            let year = row.range(of: #"<td[^>]*>\s*(19|20)\d{2}\s*</td>"#, options: .regularExpression)
                .flatMap { Int(String(row[$0]).filter(\.isNumber).prefix(4)) }
            let url = href.hasPrefix("http")
                ? href
                : "https://www.iafd.com" + (href.hasPrefix("/") ? href : "/" + href)
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            results.append(ScraperSearchResult(title: staticDecodeEntities(name), year: year, url: url))
        }
        return results
    }

    // MARK: - Fetch

    private func fetchHTML(from url: URL,
                           until ready: (@Sendable (String) -> Bool)? = nil) async throws -> String {
        // Default transport: the persistent hidden browser session — real
        // fingerprint, stored Cloudflare cookies, polite pacing. The direct
        // URLSession path below survives as the opt-out.
        if AppSettings.shared.iafdBrowserFetch {
            return try await BrowserSession.shared.fetchHTML(from: url, until: ready)
        }
        var request = URLRequest(url: url)
        // Browser-like headers: IAFD sits behind Cloudflare, which challenges
        // obviously non-browser clients.
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw MetadataFetchError.fetchFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }

        // IAFD serves ISO-8859-1 on older pages; try UTF-8 first.
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw MetadataFetchError.fetchFailed("Could not decode page text")
        }
        return html
    }

    // MARK: - Regex + HTML helpers

    /// First match's capture groups (up to 3, missing groups are "").
    private func firstMatch(_ pattern: String, in text: String) -> (String, String, String)? {
        allMatches(pattern, in: text).first
    }

    private func allMatches(_ pattern: String, in text: String) -> [(String, String, String)] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { m in
            func group(_ i: Int) -> String {
                guard m.numberOfRanges > i, let r = Range(m.range(at: i), in: text) else { return "" }
                return String(text[r])
            }
            return (group(1), group(2), group(3))
        }
    }

    /// Castbox links are relative (`person.rme/id=…`) about as often as not.
    /// A relative URL is unopenable, and the failure is silent — the menu item
    /// is there and clicking it does nothing.
    private func absoluteIAFD(_ href: String) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("http") { return trimmed }
        return "https://www.iafd.com/" + trimmed.drop(while: { $0 == "/" })
    }

    private func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeEntities(_ s: String) -> String { Self.staticDecodeEntities(s) }

    static func staticDecodeEntities(_ s: String) -> String {
        var out = s
        for (entity, char) in ["&amp;": "&", "&#39;": "'", "&quot;": "\"", "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&eacute;": "é"] {
            out = out.replacingOccurrences(of: entity, with: char)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 30-day disk cache for IAFD movie pages (App Support/DVDtoMP4/iafd-cache).
/// Challenge pages and stubs are never cached.
enum ScrapedPageCache {
    /// With the library. It IS a cache, but one whose misses cost a
    /// Cloudflare-gated round trip — an SMB read beats that every time, and a
    /// second machine inherits the pages instead of re-earning them.
    private static var dir: URL {
        if let shared = LibraryStore.scrapedPages { return shared }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DVDtoMP4/iafd-cache", isDirectory: true)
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

#if DEBUG
extension MetadataFetcher {
    /// Pinned to markup captured from the live site on 2026-08-02, in BOTH
    /// shapes: what the server sends, and what the browser hands back after
    /// DataTables has decorated the sorted column. The old parser matched the
    /// first and not the second, so every search through the browser
    /// transport reported zero results.
    static let selfTest: Void = {
        let serverRow = """
        <table id="titleresult"><tbody><tr><td><a href="https://www.iafd.com/title.rme/id=0c3d4e5f">Sample Movie 9</a></td>\
        <td>2001</td><td>Example Video</td><td></td></tr></tbody></table>
        """
        // Exactly what the live DOM returned for the same search.
        let browserRow = """
        <table id="titleresult" class="table display dataTable no-footer"><tbody><!-- RESULT ITEM END --> \
        <tr class="odd"><td class="sorting_1"><a href="https://www.iafd.com/title.rme/id=0c3d4e5f">Sample Movie 9</a></td>\
        <td>2001</td><td>Example Video</td><td></td>\
        <td class="text-center"><a href="buymovie.rme/movieid=12345">X</a></td></tr></tbody></table>
        """
        for (label, html) in [("server", serverRow), ("browser", browserRow)] {
            let hits = parseSearchResults(html)
            assert(hits.count == 1, "\(label): expected one hit, got \(hits.count)")
            assert(hits[0].title == "Sample Movie 9", "\(label): \(hits[0].title)")
            assert(hits[0].year == 2001, "\(label): year")
            assert(hits[0].url.contains("title.rme"), "\(label): url")
        }

        // A genuinely empty search: IAFD omits the table entirely. That is an
        // answer, not a failure — but only once the page has RENDERED, which
        // is what searchIsReady separates.
        assert(parseSearchResults("<html><body>comprehensive search results</body></html>").isEmpty)
        assert(searchIsReady("<html><body>comprehensive search results</body></html>"))
        assert(!searchIsReady("<html><head></head><body></body></html>"),
               "a bare shell is still loading, not an empty result")

        // Every one of these is a measured live result, not a guess about how
        // a search ought to behave. Punctuation IAFD sees is punctuation that
        // returns nothing.
        //   "Games, Gags, and Giggles"  0 hits · without commas   11
        //   "Atlas Rising!"                0 hits · "Atlas Rising"    1
        //   "Bramble & Vine 5"            0 hits · "Bramble and Vine 5"  1
        assert(searchQuery(for: "Games, Gags, and Giggles 2") == "Games%20Gags%20and%20Giggles%202")
        assert(!searchQuery(for: "A, B").contains("%2C"))
        assert(searchQuery(for: "Atlas Rising!") == "Atlas%20Rising",
               "a trailing ! is why that search returned nothing")
        // Spelled out, not dropped: "Salt Pepper 5" also returns nothing.
        assert(searchQuery(for: "Bramble & Vine 5") == "Bramble%20and%20Vine%205")
        // Escaped punctuation is the failure mode, so none may survive. %20
        // is not punctuation: a space between words is the one thing IAFD
        // does want, and it has to be encoded to reach the URL at all.
        assert(searchQuery(for: "Who? What. Yes!") == "Who%20What%20Yes",
               "punctuation must be gone, not percent-encoded")
        // An apostrophe INSIDE a word is left alone — nothing measured says
        // removing it helps, and the library is full of titles carrying one.
        assert(searchQuery(for: "Rollin N' Thunder").contains("N'"))
        // Query delimiters still can't reach the URL.
        assert(!searchQuery(for: "Rock & Roll").contains("&"))
    }()
}
#endif
