import Foundation

// One performer's IAFD page: their facts, their picture, and everything they
// are credited in.
//
// Separate from `MetadataFetcher` because it answers a different question. The
// movie scraper asks "who is on this disc"; this asks "who is this person",
// and the answer outlives any one disc — it is stored against the NAME, in the
// performer database, where every project that credits them can see it.
//
// The page is Cloudflare-gated like the rest of the site, so it rides
// `BrowserSession` for the same reason the movie pages do: plain URLSession
// gets a 403.
struct IAFDPerson: Equatable, Identifiable {
    var id: String { name }
    var name: String
    var headshot: String?
    /// The biodata table, label → value, in page order. Kept as pairs rather
    /// than as named fields: IAFD adds and drops rows (Astrology, Piercings,
    /// Website), and a struct with sixteen optional properties would need
    /// editing every time, while a list just carries whatever was there.
    var facts: [(label: String, value: String)]
    var credits: [Credit]

    struct Credit: Equatable {
        var title: String
        var year: Int?
        var distributor: String?
        /// The `<i>` notes column — "TagOne TagTwo" and friends.
        var notes: String?
        var url: String?
    }

    static func == (a: IAFDPerson, b: IAFDPerson) -> Bool {
        a.name == b.name && a.headshot == b.headshot && a.credits == b.credits
            && a.facts.map(\.label) == b.facts.map(\.label)
            && a.facts.map(\.value) == b.facts.map(\.value)
    }

    func fact(_ label: String) -> String? {
        facts.first { $0.label.caseInsensitiveCompare(label) == .orderedSame }?.value
    }
}

enum IAFDPersonScraper {

    /// Fetch and parse a person page through the browser session.
    static func fetch(_ url: URL) async throws -> IAFDPerson {
        // Wait for the NAME, not for the body: a Cloudflare interstitial is a
        // complete page too, and "we got HTML" is not "we got the person".
        let html = try await BrowserSession.shared.fetchHTML(from: url) {
            $0.range(of: #"<h1>"#, options: .caseInsensitive) != nil
        }
        // A definition with a person spec wins, as everywhere else: site
        // knowledge belongs in data. The hand-written parser below survives
        // as the fallback until the strip removes it.
        if let scraped = ScraperEngine.shared.parsePerson(html: html, url: url) {
            return IAFDPerson(name: scraped.name, headshot: scraped.headshot,
                              facts: scraped.facts,
                              credits: scraped.credits.map {
                                  .init(title: $0.title, year: $0.year,
                                        distributor: $0.distributor,
                                        notes: $0.notes, url: $0.url)
                              })
        }
        guard let person = parse(html) else { throw Failure.notAPersonPage }
        return person
    }

    enum Failure: LocalizedError {
        case notAPersonPage
        var errorDescription: String? {
            "That page has no performer on it — open Find Metadata once if IAFD is asking for a challenge."
        }
    }

    // MARK: - Parsing

    static func parse(_ html: String) -> IAFDPerson? {
        guard let name = firstGroup(#"<h1>\s*(.*?)\s*</h1>"#, in: html)
            .map({ decode(strip($0)) }), !name.isEmpty else { return nil }

        return IAFDPerson(name: name,
                          headshot: headshot(in: html),
                          facts: facts(in: html),
                          credits: credits(in: html))
    }

    /// `<img title="Photo of Jane" … src="…/headshots/jane_f_0001.jpg">`
    ///
    /// Matched on the SRC path rather than on a class or an id, because the tag
    /// carries neither — only `title`, `alt` and `src`.
    private static func headshot(in html: String) -> String? {
        firstGroup(#"<img[^>]*\ssrc="([^"]*graphics/headshots/[^"]+)""#, in: html)
    }

    /// The biodata pairs.
    ///
    /// Two things here each cost a whole field if you assume the movie page's
    /// shape, and both are pinned by the self-test:
    ///
    /// The value is a `<p class="biodata">` MOST of the time and a
    /// `<div class="biodata">` for Performer AKA. The movie scraper's
    /// `<p class="biodata">(.*?)</p>` silently drops the aliases — which is
    /// the one field on the page you cannot get anywhere else.
    ///
    /// The label is pretty-printed across lines: `<p class="bioheading">\n
    /// Performer \n AKA</p>`. Compared literally, "Performer AKA" matches
    /// nothing at all.
    static func facts(in html: String) -> [(label: String, value: String)] {
        var out: [(String, String)] = []
        let pattern = #"<p class="bioheading">(.*?)</p>\s*<(p|div) class="biodata">(.*?)</\2>"#
        for match in allGroups(pattern, in: html, groups: [1, 3]) {
            let label = squashed(decode(strip(match[0])))
            let value = squashed(decode(strip(match[1])))
            guard !label.isEmpty, !value.isEmpty else { continue }
            // "No data" is the page saying it doesn't know, which is not a
            // fact worth storing and not one worth showing.
            guard value.caseInsensitiveCompare("No data") != .orderedSame else { continue }
            out.append((label, value))
        }
        return out
    }

    /// The filmography, from `table#personal`.
    ///
    /// The row regex asks for a `title.rme` link and takes the cells around it;
    /// it does NOT require a bare `<td>`. That is the exact trap the movie
    /// SEARCH parser fell into: DataTables decorates the sorted column as
    /// `<td class="sorting_1">` once the browser has drawn it, so a pattern
    /// written against the served HTML matches nothing through a real browser
    /// — which is the only transport that gets past Cloudflare in the first
    /// place. Here the first cell of every row is that decorated one.
    static func credits(in html: String) -> [IAFDPerson.Credit] {
        let table = firstGroup(#"<table[^>]*id="personal"[^>]*>(.*?)</table>"#, in: html) ?? html
        var out: [IAFDPerson.Credit] = []
        for row in allGroups(#"<tr[^>]*>(.*?)</tr>"#, in: table, groups: [1]).map({ $0[0] }) {
            let cells = allGroups(#"<td[^>]*>(.*?)</td>"#, in: row, groups: [1]).map { $0[0] }
            guard cells.count >= 2 else { continue }
            let title = squashed(decode(strip(cells[0])))
            guard !title.isEmpty else { continue }
            let url = firstGroup(#"href="([^"]*title\.rme[^"]*)""#, in: cells[0])
            let year = Int(squashed(strip(cells[1])))
            let distributor = cells.count > 2 ? nilIfEmpty(squashed(decode(strip(cells[2])))) : nil
            let notes = cells.count > 3 ? nilIfEmpty(squashed(decode(strip(cells[3])))) : nil
            out.append(.init(title: title, year: year, distributor: distributor,
                             notes: notes, url: url.map(absolute)))
        }
        return out
    }

    // MARK: - Small helpers

    static func absolute(_ href: String) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("http") { return trimmed }
        return "https://www.iafd.com/" + trimmed.drop(while: { $0 == "/" })
    }

    private static func nilIfEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }

    private static func strip(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }

    /// `&nbsp;` is the empty cell on this page, so it has to collapse to
    /// nothing rather than to a space that reads as content.
    private static func decode(_ s: String) -> String {
        s.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private static func squashed(_ s: String) -> String {
        s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstGroup(_ pattern: String, in text: String) -> String? {
        allGroups(pattern, in: text, groups: [1]).first?[0]
    }

    private static func allGroups(_ pattern: String, in text: String,
                                  groups: [Int]) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern,
                                                options: [.dotMatchesLineSeparators,
                                                          .caseInsensitive])
        else { return [] }
        let full = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: full).compactMap { match in
            let values = groups.compactMap { index -> String? in
                guard index < match.numberOfRanges,
                      let range = Range(match.range(at: index), in: text) else { return nil }
                return String(text[range])
            }
            return values.count == groups.count ? values : nil
        }
    }
}

#if DEBUG
extension IAFDPersonScraper {
    /// Markup captured from a live person page, not invented. Every quirk
    /// asserted below was found by reading the real thing.
    static func selfTest() {
        let html = """
        <html><body><h1>Jane</h1>
        <img title="Photo of Jane" alt="Photo of Jane" src="https://www.iafd.com/graphics/headshots/jane_f_0001.jpg">
        <p class="bioheading">
                            Performer
                            AKA</p><div class="biodata">
        \t\tNo known aliases

        </div>
        <p class="bioheading">Birthday</p><p class="biodata"><a href="/calendar.asp?calmonth=11">November 23, 1979</a> (46 years old)</p>
        <p class="bioheading">Gender</p><p class="biodata">Woman</p>
        <p class="bioheading">Height</p><p class="biodata">No data</p>
        <table id="personal"><tbody>
        <tr class="odd"><td class="sorting_1"><a href="https://www.iafd.com/title.rme/id=0a1b2c3d">Sample Series 35: Opening Night</a></td><td>2000</td><td><a href="/distrib.rme/distrib=101/acme%2dvideo.htm">Acme Video</a></td><td><i>Sample</i></td><td class="text-center">&nbsp;</td><td class="text-center">&nbsp;</td></tr>
        <tr class="even"><td class="sorting_1"><a href="https://www.iafd.com/title.rme/id=0b2c3d4e">Adventures of Sample Man 4</a></td><td>2006</td><td><a href="/distrib.rme/distrib=102/example.htm">Example Enterprises</a></td><td></td><td class="text-center">&nbsp;</td><td class="text-center">&nbsp;</td></tr>
        </tbody></table></body></html>
        """

        guard let person = parse(html) else { assertionFailure("no person parsed"); return }
        assert(person.name == "Jane", person.name)
        assert(person.headshot?.hasSuffix("jane_f_0001.jpg") == true, person.headshot ?? "nil")

        // The label is pretty-printed across three lines in the real page.
        // Compared literally, "Performer AKA" matches nothing.
        assert(person.fact("Performer AKA") == "No known aliases",
               "aliases: \(person.fact("Performer AKA") ?? "nil")")
        // ...and its value is a DIV while every other one is a P. A pattern
        // that assumes <p> drops the one field only this page carries.
        assert(person.facts.contains { $0.label == "Gender" && $0.value == "Woman" })
        // "No data" is the page admitting it doesn't know. Not a fact.
        assert(person.fact("Height") == nil, "No data is not a value")

        // Filmography. The first cell is DataTables' decorated
        // <td class="sorting_1"> — requiring a bare <td> is what made the
        // movie search parser return zero rows through a real browser.
        assert(person.credits.count == 2, "\(person.credits.count) credits")
        let first = person.credits[0]
        assert(first.title == "Sample Series 35: Opening Night", first.title)
        assert(first.year == 2000)
        assert(first.distributor == "Acme Video", first.distributor ?? "nil")
        assert(first.notes == "Sample", first.notes ?? "nil")
        assert(first.url?.contains("title.rme") == true)
        // An empty notes cell is nil, not "".
        assert(person.credits[1].notes == nil)
        // Relative distributor links must not leave a relative person URL
        // behind — a relative URL opens nothing and says nothing.
        assert(absolute("/person.rme/id=1") == "https://www.iafd.com/person.rme/id=1")
        assert(absolute("https://www.iafd.com/person.rme/id=1")
               == "https://www.iafd.com/person.rme/id=1")

        // A page with no <h1> is a challenge page or an error, and must be
        // refused rather than stored as a performer with no name.
        assert(parse("<html><body>Just a moment…</body></html>") == nil)
    }
}
#endif
