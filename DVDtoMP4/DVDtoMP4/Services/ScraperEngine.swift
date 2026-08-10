import Foundation

// Declarative site scrapers, Stash-style: the app ships the ENGINE, and each
// site's knowledge lives in a data file under scrapers/ that anyone can edit
// or add without touching Swift. No executable plugins — a definition is
// selectors and regexes, so a bad one can misparse a page but can't run code.
//
// XPath comes from Foundation: XMLDocument's .documentTidyHTML option parses
// real-world HTML and answers nodes(forXPath:). No third-party packages, per
// this project's rule.
//
// Definitions are JSON rather than Stash's YAML because the system JSON
// decoder is free and a YAML parser would be a dependency (or 300 lines).
// The shape is otherwise the same idea, so translating a Stash .yml is
// mechanical.

struct ScraperDefinition: Codable {
    let name: String
    /// Hosts this definition claims, matched as suffixes ("iafd.com").
    let hosts: [String]
    /// "…searchstring={query}" — {query} is percent-encoded at use.
    var searchURL: String?
    /// Loaded first so the search request carries a session (age gates,
    /// Cloudflare). Optional.
    var landingURL: String?
    var movie: MovieSpec?
    /// Order in the Find Metadata menu and in an automatic run — lower first.
    /// The release-facts sources go before the credits sources, because a
    /// Marketplace match feeds the credits lookup the exact title to search
    /// for. Absent sorts last, alphabetically, so a dropped-in definition
    /// appears without having to claim a rank.
    var priority: Int?
    /// How to run and read this site's title search. `= nil` so definitions
    /// written before the key existed still decode, and StashScraperImport's
    /// memberwise construction still compiles.
    var search: SearchSpec? = nil
    /// How to read a performer page. Same story.
    var person: PersonSpec? = nil
    /// Short stable identifier used in per-source filenames
    /// (Metadata/scraper-<slug>.md). Existing libraries were written by a
    /// writer with its own abbreviations, so a definition can claim the one
    /// already on disk rather than orphaning every project's record.
    var slug: String? = nil
    /// SF Symbol for the chooser.
    var icon: String? = nil
    /// One sentence on what this source is actually FOR.
    var summary: String? = nil
    /// What a missed lookup costs, for logs and the chooser's unfinished
    /// state ("cover art and release facts are missing").
    var missingNote: String? = nil
    /// How the VISIBLE in-app browser drives this site. All data: gates,
    /// product-page shape, result selectors are facts about a site.
    var browser: BrowserSpec? = nil

    var effectiveSlug: String {
        slug ?? name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    struct BrowserSpec: Codable {
        /// The search a visible browser loads ({query}); falls back to
        /// search.url / searchURL when absent.
        var searchURL: String?
        /// Requested FIRST so the session carries the age-gate cookie, then
        /// the real destination loads.
        var gateURL: String?
        /// Clicked when the gate reappears mid-browse.
        var gateClickSelector: String?
        /// Regex on the URL path: this page is a DVD's own, not a search or
        /// a browse page. Absent means any page on the host can be imported.
        var productPath: String?
        /// CSS selector for candidate links on a results page.
        var resultLinkSelector: String?
    }

    /// Is this URL a DVD's own page rather than a search or browse page?
    func isProductPage(_ url: URL) -> Bool {
        guard let pattern = browser?.productPath else { return true }
        return url.path.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    struct Field: Codable {
        let xpath: String
        /// Applied in order to the extracted string.
        var postProcess: [Step]?

        struct Step: Codable {
            var regex: String?
            var with: String?
        }
    }

    struct MovieSpec: Codable {
        var title: Field?
        var year: Field?
        var studio: [Field]?          // tried in order, first non-empty wins
        var cast: CastSpec?
        var scenes: SceneSpec?
        /// Anything else worth keeping, by label: Released, SKU, UPC, …
        var fields: [String: Field]?
        /// Cover art URLs on the movie page, tried in order. Data rather
        /// than code for the same reason as everything else here: which img
        /// is the front cover is a fact about a site.
        var artwork: ArtworkSpec?
    }

    struct ArtworkSpec: Codable {
        var front: [Field]?
        var back: [Field]?
    }

    struct CastSpec: Codable {
        /// One node per credited performer.
        let rows: String
        let name: String
        var headshot: String?
        /// The performer's own page, when the row links one — kept
        /// library-wide against the name.
        var person: String?
        /// Substrings that mark a row male.
        var maleMarkers: [String]?
        /// Substrings that mark a row female. A row matching NEITHER list is
        /// unknown, not female — IAFD headshots often carry no marker at all
        /// ("MrDoe.jpg"), and reading those as female put men in the cast.
        /// Unknowns are settled by who leads a scene breakdown.
        var femaleMarkers: [String]?
    }

    struct SceneSpec: Codable {
        let rows: String
        let number: String
        let performers: String
        /// The scene's own title, when the page names scenes.
        var title: String?
        /// Duration in minutes (digits extracted).
        var minutes: String?
        /// Upper bound on where the scene starts, in SECONDS — the whole
        /// reason a scene breakdown can place a rip boundary rather than only
        /// name it. A site that carries a scene's first-preview timecode (or
        /// any start marker) exposes it here; without it the Scene Ripper's
        /// "Use these N scenes" button can't offer the scenes, by design.
        var startsBefore: String?
    }

    struct SearchSpec: Codable {
        /// "…?searchstring={query}" — {query} is the transformed,
        /// percent-encoded title.
        let url: String
        /// Applied to the raw title BEFORE encoding. A site's measured search
        /// quirks live here as data — commas removed rather than escaped, an
        /// ampersand spelled out — because each one cost a real lookup that
        /// returned zero results to learn, and hardcoding them meant only one
        /// site could ever have them.
        var queryTransforms: [Field.Step]?
        /// Any of these appearing in the page (case-insensitive) means the
        /// results have rendered. Without a readiness marker, "still loading"
        /// and "no such film" are the same empty list.
        var readyMarkers: [String]?
        /// One node per candidate row.
        let rows: String
        let title: String
        var href: String?
        /// Node(s) whose text carries a standalone 4-digit year.
        var year: String?
    }

    struct PersonSpec: Codable {
        var name: Field?
        var headshot: Field?
        var facts: FactsSpec?
        var credits: CreditsSpec?

        struct FactsSpec: Codable {
            /// One node per label; `value` is evaluated relative to it.
            let labels: String
            let value: String
            /// Values that mean the site has no answer ("No data") — those
            /// are absences, not facts.
            var absentMarkers: [String]?
        }

        struct CreditsSpec: Codable {
            let rows: String
            let title: String
            var href: String?
            var year: String?
            var distributor: String?
            var notes: String?
        }
    }
}

/// One performer's page, as a definition reads it: their facts, their
/// picture, and everything they are credited in. Stored against the NAME in
/// the performer database, where every project that credits them can see it.
struct ScrapedPerson: Equatable, Identifiable {
    var id: String { name }
    var name: String
    var headshot: String?
    /// The biodata table, label → value, in page order. Pairs rather than
    /// named fields: sites add and drop rows, and a struct with sixteen
    /// optional properties would need editing every time.
    var facts: [(label: String, value: String)]
    var credits: [Credit]

    struct Credit: Equatable {
        var title: String
        var year: Int?
        var distributor: String?
        var notes: String?
        var url: String?
    }

    static func == (a: ScrapedPerson, b: ScrapedPerson) -> Bool {
        a.name == b.name && a.headshot == b.headshot && a.credits == b.credits
            && a.facts.map(\.label) == b.facts.map(\.label)
            && a.facts.map(\.value) == b.facts.map(\.value)
    }

    func fact(_ label: String) -> String? {
        facts.first { $0.label.caseInsensitiveCompare(label) == .orderedSame }?.value
    }
}

enum ScraperEngineError: LocalizedError {
    case badHTML(String)

    var errorDescription: String? {
        switch self {
        case .badHTML(let why): "Could not parse the page: \(why)"
        }
    }
}

/// Fetch and read one performer's page with whichever definition claims it.
/// The page rides `BrowserSession` because such sites tend to be
/// challenge-gated — plain URLSession gets a 403.
enum PersonScraper {
    static func fetch(_ url: URL) async throws -> ScrapedPerson {
        // Wait for the NAME, not for the body: an interstitial is a complete
        // page too, and "we got HTML" is not "we got the person".
        let html = try await BrowserSession.shared.fetchHTML(from: url) {
            $0.range(of: #"<h1"#, options: .caseInsensitive) != nil
        }
        guard let person = ScraperEngine.shared.parsePerson(html: html, url: url) else {
            throw Failure.notAPersonPage
        }
        return person
    }

    enum Failure: LocalizedError {
        case notAPersonPage
        var errorDescription: String? {
            "That page has no performer on it — if the site wants a challenge solved, open Find Metadata once."
        }
    }
}

final class ScraperEngine {
    static let shared = ScraperEngine()

    private var cached: [ScraperDefinition]?

    /// Where definitions come from, in priority order: the user's own folder
    /// first so a local edit beats anything else. The app bundle is
    /// deliberately NOT on this list — the product ships empty and
    /// definitions install from the plugins repo into App Support.
    static func searchPaths() -> [URL] {
        var paths: [URL] = []
        if let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first {
            paths.append(support.appendingPathComponent("DVDtoMP4/scrapers", isDirectory: true))
        }
        // Dev checkout: whatever the user set as their tools directory. No
        // hardcoded clone path — see toolRoots.
        paths.append(contentsOf: AppSettings.shared.toolRoots.map {
            $0.appendingPathComponent("scrapers", isDirectory: true)
        })
        return paths
    }

    func definitions() -> [ScraperDefinition] {
        if let cached { return cached }
        var found: [ScraperDefinition] = []
        var seen = Set<String>()
        /// Definitions that were present and were NOT loaded, with why —
        /// surfaced in Settings rather than swallowed, so a file that looks
        /// installed and does nothing can be explained.
        var skipped: [(file: String, reason: String)] = []
        for directory in Self.searchPaths() {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files {
                guard ["json", "yml", "yaml"].contains(file.pathExtension.lowercased()) else { continue }
                guard let data = try? Data(contentsOf: file) else { continue }
                // The SAME decoder install-validation uses — so a plugin that
                // installs cannot then vanish from the engine, and a malformed
                // one is skipped WITH its reason (JSON included) rather than
                // dropped silently. A scraper that half-loads or disappears
                // without explanation is worse than one that isn't there.
                let (definition, why) = Self.decode(data, filename: file.lastPathComponent)
                if let why { skipped.append((file.lastPathComponent, why)) }
                guard let definition,
                      seen.insert(definition.name.lowercased()).inserted else { continue }
                found.append(definition)
            }
        }
        cached = found
        skippedDefinitions = skipped
        return found
    }

    /// What was in the folder, could not be read, and why.
    private(set) var skippedDefinitions: [(file: String, reason: String)] = []

    /// Forget loaded definitions — a dropped-in file takes effect without a
    /// relaunch.
    func reload() { cached = nil }

    /// The one decoder for both formats — JSON natively, YAML via the Stash
    /// importer — used by both disk loading and install validation, so the two
    /// can never disagree about whether a file is a valid definition. Returns
    /// a reason string on failure for the caller to surface.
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

    func definition(for url: URL) -> ScraperDefinition? {
        guard let host = url.host?.lowercased() else { return nil }
        return definitions().first { definition in
            definition.hosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }

    /// Which definition claims a page SAVED TO DISK, where no URL survives:
    /// the site's own hostname is all over its markup (canonical links,
    /// asset URLs), so the definition whose hosts appear most wins.
    func definition(forSavedPage html: String) -> ScraperDefinition? {
        Self.definition(forSavedPage: html, among: definitions())
    }

    static func definition(forSavedPage html: String,
                           among candidates: [ScraperDefinition]) -> ScraperDefinition? {
        let lowered = html.lowercased()
        let scored = candidates.map { definition in
            (definition, definition.hosts.reduce(0) { count, host in
                count + lowered.components(separatedBy: host.lowercased()).count - 1
            })
        }
        return scored.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    // MARK: - Parsing

    /// Scrape a movie page with whichever definition claims its host.
    /// Returns nil when no definition matches — the caller falls back.
    func parseMovie(html: String, url: URL) throws -> MovieMetadata? {
        guard let definition = definition(for: url) else { return nil }
        return try parseMovie(html: html, url: url, definition: definition)
    }

    func parseMovie(html: String, url: URL, definition: ScraperDefinition) throws -> MovieMetadata? {
        guard let spec = definition.movie else { return nil }
        guard let data = html.data(using: .utf8),
              let document = try? XMLDocument(data: data, options: [.documentTidyHTML])
        else { throw ScraperEngineError.badHTML("HTML would not tidy into a document") }

        let title = spec.title.flatMap { first(spec: $0, in: document) } ?? ""
        let year = spec.year.flatMap { first(spec: $0, in: document) }.flatMap(Int.init)
        let studio = (spec.studio ?? []).compactMap { first(spec: $0, in: document) }
            .first { !$0.isEmpty }
        guard !title.isEmpty else { throw ScraperEngineError.badHTML("no title matched") }

        var cast: [Performer] = []
        var unknownGender: Set<String> = []
        if let castSpec = spec.cast {
            for row in nodes(castSpec.rows, in: document) {
                guard let name = text(castSpec.name, under: row), !name.isEmpty,
                      !cast.contains(where: { $0.name == name }) else { continue }
                let markup = row.xmlString
                func marked(_ markers: [String]?) -> Bool {
                    (markers ?? []).contains { markup.range(of: $0, options: [.caseInsensitive]) != nil }
                }
                let male = marked(castSpec.maleMarkers)
                if !male, !marked(castSpec.femaleMarkers), castSpec.femaleMarkers != nil {
                    unknownGender.insert(name)
                }
                let headshot = castSpec.headshot.flatMap { text($0, under: row) }
                let person = castSpec.person.flatMap { text($0, under: row) }
                    .map { Self.absolute($0, base: url) }
                cast.append(Performer(name: name, female: !male, headshot: headshot,
                                      iafd: person))
            }
        }
        // Unknowns still count as female for the scene heuristic below (the
        // woman is credited first either way); they get settled afterwards.
        let females = Set(cast.filter(\.female).map(\.name))

        var scenes: [SceneCredit] = []
        if let sceneSpec = spec.scenes {
            var sequence = 0
            for row in nodes(sceneSpec.rows, in: document) {
                guard let numberText = text(sceneSpec.number, under: row),
                      let names = text(sceneSpec.performers, under: row)
                else { continue }
                sequence += 1
                // Labels are not always "Scene N" — a trailing "Bonus" row is
                // a real scene and used to be dropped for having no digits.
                // Fall back to the row's position.
                let number = Int(numberText.filter(\.isNumber)) ?? sequence
                let people = names.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !people.isEmpty else { continue }
                // The woman is credited first; prefer one the cast confirms.
                let female = people.first(where: { females.contains($0) }) ?? people[0]
                // Everything the spec can offer about the scene rides along, so
                // a rip can be named AND placed: the full cast (not just the
                // lead), a title, minutes, and the start bound the Scene Ripper
                // needs. Each is nil when the definition doesn't carry it.
                let minutes = sceneSpec.minutes.flatMap { text($0, under: row) }
                    .flatMap { Int($0.filter(\.isNumber)) }
                let startsBefore = sceneSpec.startsBefore.flatMap { text($0, under: row) }
                    .flatMap { Int($0.filter(\.isNumber)) }
                let sceneTitle = sceneSpec.title.flatMap { text($0, under: row) }
                // `performers` is the women (what a rip is named from);
                // `detail` is the row as written, men included, for the reader.
                let women = people.filter { females.contains($0) }
                scenes.append(SceneCredit(number: number, femalePerformer: female,
                                          detail: people.joined(separator: ", "),
                                          title: sceneTitle,
                                          minutes: minutes,
                                          startsBefore: startsBefore,
                                          performers: women.isEmpty ? nil : women))
            }
        }

        var extras: [String: String] = [:]
        for (label, field) in spec.fields ?? [:] {
            if let value = first(spec: field, in: document), !value.isEmpty { extras[label] = value }
        }

        // Settle the unmarked: leading a scene breakdown proves female, and
        // nothing else on the page speaks to it — so whoever is left stays out
        // of the cast list. They keep their place in the hidden all-performers
        // line, so the Scene Ripper still offers every credited name.
        let sceneLeads = Set(scenes.map(\.femalePerformer))
        let settled = cast.map { performer in
            unknownGender.contains(performer.name)
                ? Performer(name: performer.name,
                                female: sceneLeads.contains(performer.name),
                                headshot: performer.headshot,
                                iafd: performer.iafd)
                : performer
        }
        // Keep the person links library-wide, here rather than at each
        // caller — this is the only code that ever sees them; metadata.md's
        // hidden cast line carries names and gender, not URLs.
        PerformerStore.shared.notePersonLinks(
            settled.compactMap { p in p.iafd.map { (p.name, $0) } })
        return MovieMetadata(title: title, year: year ?? 0, studio: studio, scenes: scenes,
                            allPerformers: settled, sourceURL: url.absoluteString, fields: extras,
                            scraperName: definition.name)
    }

    // MARK: - Search

    /// The definition the credits lookups should use: it can search, and its
    /// movie page yields scene credits. Derived from capability, never from a
    /// name — the binary must not know what any site is called.
    var creditsDefinition: ScraperDefinition? {
        definitions().filter { $0.search != nil && $0.movie?.scenes != nil }
            .sorted { ($0.priority ?? .max, $0.name) < ($1.priority ?? .max, $1.name) }
            .first
    }

    /// The full search URL for a title, with the definition's query
    /// transforms applied and the result percent-encoded.
    static func searchURL(for title: String, definition: ScraperDefinition) -> URL? {
        guard let spec = definition.search else { return nil }
        return URL(string: spec.url.replacingOccurrences(
            of: "{query}", with: transformedQuery(for: title, definition: definition)))
    }

    /// The search title with the definition's queryTransforms applied and
    /// percent-encoded — the ONE place a site's measured search quirks (commas
    /// removed, ampersand spelled out) turn into a URL query. Both the
    /// background fetcher and the visible browser substitute this into their
    /// template, so an interactive search can't skip the transforms the
    /// automatic path applies.
    static func transformedQuery(for title: String, definition: ScraperDefinition) -> String {
        var value = title
        for step in definition.search?.queryTransforms ?? [] {
            guard let pattern = step.regex,
                  let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(value.startIndex..., in: value)
            value = regex.stringByReplacingMatches(in: value, range: range,
                                                   withTemplate: step.with ?? "")
        }
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // Query delimiters can never reach the URL raw — left unescaped by
        // .urlQueryAllowed they would split the URL itself.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?;,#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Has this search page finished rendering? Only a marker from the spec
    /// can answer — an empty results table and a page still drawing look
    /// identical without one. No markers means "any HTML counts".
    static func searchIsReady(_ html: String, spec: ScraperDefinition.SearchSpec) -> Bool {
        guard let markers = spec.readyMarkers, !markers.isEmpty else { return true }
        return markers.contains { html.range(of: $0, options: .caseInsensitive) != nil }
    }

    /// Candidate rows out of a results page. XPath works on the tidied DOM,
    /// which is what makes this immune to the trap the old string parser fell
    /// into: DataTables decorating the sorted column as
    /// `<td class="sorting_1">` once a real browser has drawn the page.
    func parseSearch(html: String, definition: ScraperDefinition, base: URL? = nil)
        -> [ScraperSearchResult] {
        guard let spec = definition.search,
              let data = html.data(using: .utf8),
              let document = try? XMLDocument(data: data, options: [.documentTidyHTML])
        else { return [] }
        var results: [ScraperSearchResult] = []
        var seen = Set<String>()
        for row in nodes(spec.rows, in: document) {
            guard let title = text(spec.title, under: row).map(Self.squashed),
                  !title.isEmpty else { continue }
            let href = spec.href.flatMap { text($0, under: row) }
            let url = href.map { Self.absolute($0, base: base ?? URL(string: spec.url)) } ?? ""
            guard seen.insert(url.isEmpty ? title : url).inserted else { continue }
            results.append(ScraperSearchResult(title: title,
                                               year: Self.year(in: spec.year, under: row, engine: self),
                                               url: url))
        }
        return results
    }

    // MARK: - Person pages

    /// A performer page, read with whichever definition claims its host.
    /// nil when no definition matches or the page has no name on it — a
    /// challenge page or an error must be refused rather than stored as a
    /// performer with no name.
    func parsePerson(html: String, url: URL) -> ScrapedPerson? {
        guard let definition = definition(for: url) else { return nil }
        return parsePerson(html: html, url: url, definition: definition)
    }

    func parsePerson(html: String, url: URL, definition: ScraperDefinition) -> ScrapedPerson? {
        guard let spec = definition.person,
              let data = html.data(using: .utf8),
              let document = try? XMLDocument(data: data, options: [.documentTidyHTML])
        else { return nil }

        guard let name = spec.name.flatMap({ first(spec: $0, in: document) })
            .map(Self.squashed), !name.isEmpty else { return nil }

        var facts: [(label: String, value: String)] = []
        if let factSpec = spec.facts {
            for labelNode in nodes(factSpec.labels, in: document) {
                // The label can be pretty-printed across lines and the value
                // can be a different ELEMENT than its siblings (a div where
                // every other row is a p) — both cost a whole field when the
                // reading assumes one shape, so labels squash and the value
                // xpath decides its own element test.
                guard let label = text(".", under: labelNode).map(Self.squashed), !label.isEmpty,
                      let value = text(factSpec.value, under: labelNode).map(Self.squashed),
                      !value.isEmpty else { continue }
                // "No data" is the site saying it doesn't know: an absence,
                // not a fact worth storing.
                guard !(factSpec.absentMarkers ?? []).contains(where: {
                    value.caseInsensitiveCompare($0) == .orderedSame }) else { continue }
                facts.append((label, value))
            }
        }

        var credits: [ScrapedPerson.Credit] = []
        if let creditSpec = spec.credits {
            for row in nodes(creditSpec.rows, in: document) {
                guard let title = text(creditSpec.title, under: row).map(Self.squashed),
                      !title.isEmpty else { continue }
                let href = creditSpec.href.flatMap { text($0, under: row) }
                // An empty notes cell is nil, not "".
                credits.append(.init(
                    title: title,
                    year: Self.year(in: creditSpec.year, under: row, engine: self),
                    distributor: creditSpec.distributor.flatMap { text($0, under: row) }
                        .map(Self.squashed).flatMap { $0.isEmpty ? nil : $0 },
                    notes: creditSpec.notes.flatMap { text($0, under: row) }
                        .map(Self.squashed).flatMap { $0.isEmpty ? nil : $0 },
                    url: href.map { Self.absolute($0, base: url) }))
            }
        }

        return ScrapedPerson(name: name,
                             headshot: spec.headshot.flatMap { first(spec: $0, in: document) },
                             facts: facts, credits: credits)
    }

    /// Cover URLs off a movie page, resolved absolute. Either side nil when
    /// the definition has no artwork spec or nothing matched.
    func artworkURLs(html: String, url: URL) -> (front: URL?, back: URL?) {
        guard let spec = definition(for: url)?.movie?.artwork,
              let data = html.data(using: .utf8),
              let document = try? XMLDocument(data: data, options: [.documentTidyHTML])
        else { return (nil, nil) }
        func pick(_ fields: [ScraperDefinition.Field]?) -> URL? {
            for field in fields ?? [] {
                if let value = first(spec: field, in: document), !value.isEmpty {
                    return URL(string: Self.absolute(value, base: url))
                }
            }
            return nil
        }
        return (pick(spec.front), pick(spec.back))
    }

    // MARK: - Shared pieces

    /// A relative link opens nothing and fails silently — resolve every href
    /// against the page (or the definition's own search URL) before it leaves
    /// the engine.
    static func absolute(_ href: String, base: URL?) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("http") { return trimmed }
        guard let base, let resolved = URL(string: trimmed, relativeTo: base) else { return trimmed }
        return resolved.absoluteString
    }

    static func squashed(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first standalone 4-digit year in the named cell(s) — "lives in a
    /// later cell" is as much as any site promises.
    private static func year(in xpath: String?, under row: XMLNode, engine: ScraperEngine) -> Int? {
        guard let xpath else { return nil }
        // A cell that IS a year wins over one that merely CONTAINS a year: with
        // a loose xpath like "./td" the title cell ("Debbie Does Dallas 1999")
        // comes first and would otherwise be read as the release year. Only if
        // no cell is a bare year do we fall back to an embedded match.
        var embedded: Int?
        for node in engine.nodes(xpath, in: row) {
            guard let value = node.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            else { continue }
            if value.range(of: #"^(19|20)\d{2}$"#, options: .regularExpression) != nil {
                return Int(value)
            }
            if embedded == nil,
               let match = value.range(of: #"\b(19|20)\d{2}\b"#, options: .regularExpression) {
                embedded = Int(value[match])
            }
        }
        return embedded
    }

    // MARK: - XPath helpers

    private func nodes(_ xpath: String, in node: XMLNode) -> [XMLNode] {
        ((try? node.nodes(forXPath: xpath)) ?? [])
    }

    private func text(_ xpath: String, under node: XMLNode) -> String? {
        nodes(xpath, in: node).compactMap { $0.stringValue }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private func first(spec: ScraperDefinition.Field, in document: XMLDocument) -> String? {
        guard var value = text(spec.xpath, under: document) else { return nil }
        for step in spec.postProcess ?? [] {
            guard let pattern = step.regex else { continue }
            let replacement = step.with ?? ""
            let range = NSRange(value.startIndex..., in: value)
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
            else { continue }
            value = regex.stringByReplacingMatches(in: value, range: range, withTemplate: replacement)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }
}

#if DEBUG
extension ScraperEngine {
    /// The engine's traps, pinned against a SYNTHETIC definition and markup
    /// whose SHAPES were captured from live pages (names scrubbed). The site
    /// knowledge itself ships as data in a plugins repo — what must never
    /// regress here is the MECHANISM: each of these shapes once cost a whole
    /// feature when a parser assumed the simpler one.
    static func selfTest() {
        let json = """
        {
          "name": "TestSite",
          "hosts": ["example.test"],
          "search": {
            "url": "https://www.example.test/results.asp?searchstring={query}",
            "queryTransforms": [
              { "regex": "&", "with": " and " },
              { "regex": "[^\\\\p{L}\\\\p{N} '-]", "with": " " }
            ],
            "readyMarkers": ["comprehensive search results", "id=\\"titleresult\\""],
            "rows": "//table[@id='titleresult']//tr[.//a[contains(@href,'title.rme')]]",
            "title": ".//a[contains(@href,'title.rme')]",
            "href": ".//a[contains(@href,'title.rme')]/@href",
            "year": "./td"
          },
          "person": {
            "name": { "xpath": "//h1" },
            "headshot": { "xpath": "//img[contains(@src,'/headshots/')]/@src" },
            "facts": {
              "labels": "//p[@class='bioheading']",
              "value": "./following-sibling::*[1][self::p or self::div][@class='biodata']",
              "absentMarkers": ["No data"]
            },
            "credits": {
              "rows": "//table[@id='personal']//tr[.//a[contains(@href,'title.rme')]]",
              "title": ".//a[contains(@href,'title.rme')]",
              "href": ".//a[contains(@href,'title.rme')]/@href",
              "year": "./td[2]",
              "distributor": ".//a[contains(@href,'distrib')]",
              "notes": ".//i"
            }
          },
          "movie": {
            "title": { "xpath": "//h1" },
            "cast": { "rows": "//span[@class='perf']", "name": "." },
            "scenes": {
              "rows": "//table[@id='scenes']//tr",
              "number": "./td[1]",
              "performers": "./td[2]",
              "title": "./td[3]",
              "minutes": "./td[4]",
              "startsBefore": "./td[5]"
            }
          }
        }
        """
        guard let definition = try? JSONDecoder().decode(ScraperDefinition.self,
                                                         from: Data(json.utf8)) else {
            assertionFailure("the synthetic definition must decode"); return
        }

        // A definition written before search/person existed still decodes.
        let legacy = """
        { "name": "Old", "hosts": ["old.test"],
          "movie": { "title": { "xpath": "//h1" } } }
        """
        let old = try? JSONDecoder().decode(ScraperDefinition.self, from: Data(legacy.utf8))
        assert(old != nil && old?.search == nil && old?.person == nil,
               "new keys must be optional or every shipped definition breaks")

        // Query building. Each rule was measured against a live site: commas
        // REMOVED (percent-encoding them preserves the zero results), the
        // ampersand SPELLED OUT, an apostrophe inside a word left alone.
        func query(_ title: String) -> String {
            searchURL(for: title, definition: definition)!.absoluteString
                .components(separatedBy: "searchstring=").last ?? ""
        }
        assert(query("Games, Gags, and Giggles 2") == "Games%20Gags%20and%20Giggles%202",
               query("Games, Gags, and Giggles 2"))
        assert(!query("A, B").contains("%2C"), "a comma must be gone, not escaped")
        assert(query("Atlas Rising!") == "Atlas%20Rising", "trailing punctuation goes")
        assert(query("Bramble & Vine 5") == "Bramble%20and%20Vine%205", "spelled out, not dropped")
        assert(query("Rollin N' Thunder").contains("N'"), "in-word apostrophes stay")
        assert(!query("Rock & Roll").contains("&"), "query delimiters can't reach the URL")

        // Readiness: the heading is on the page whether or not anything
        // matched, so it separates "still loading" from an answer.
        let spec = definition.search!
        assert(searchIsReady("<body>comprehensive search results</body>", spec: spec))
        assert(!searchIsReady("<html><head></head><body></body></html>", spec: spec),
               "a bare shell is still loading, not an empty result")

        // BOTH shapes of the same results page: what the server sends, and
        // what a real browser hands back after DataTables decorates the
        // sorted column. The old string parser matched the first and not the
        // second, so every search through the browser transport — the only
        // transport that passes the challenge — reported zero results.
        let serverRow = """
        <table id="titleresult"><tbody><tr><td><a href="https://www.example.test/title.rme/id=0c3d4e5f">Sample Movie 9</a></td>\
        <td>2001</td><td>Example Video</td><td></td></tr></tbody></table>
        """
        let browserRow = """
        <table id="titleresult" class="table display dataTable no-footer"><tbody><!-- RESULT ITEM END --> \
        <tr class="odd"><td class="sorting_1"><a href="https://www.example.test/title.rme/id=0c3d4e5f">Sample Movie 9</a></td>\
        <td>2001</td><td>Example Video</td><td></td>\
        <td class="text-center"><a href="buymovie.rme/movieid=12345">X</a></td></tr></tbody></table>
        """
        for (label, html) in [("server", serverRow), ("browser", browserRow)] {
            let hits = shared.parseSearch(html: html, definition: definition)
            assert(hits.count == 1, "\(label): expected one hit, got \(hits.count)")
            assert(hits[0].title == "Sample Movie 9", "\(label): \(hits[0].title)")
            assert(hits[0].year == 2001, "\(label): year")
            assert(hits[0].url.contains("title.rme"), "\(label): url")
        }
        assert(shared.parseSearch(html: "<body>comprehensive search results</body>",
                                  definition: definition).isEmpty,
               "no table at all is a genuine miss, not a parse failure")

        // A movie page's scene breakdown carries the timing the Scene Ripper
        // needs — a scene with a start bound can PLACE a cut, not just name it.
        // parseMovie must populate startsBefore/minutes/title/performers, or
        // the "use these scenes" button has nothing to offer.
        let movieHTML = """
        <html><body><h1>Sample Movie 9</h1>
        <span class="perf">Jane Doe</span><span class="perf">Mary Smith</span>
        <table id="scenes"><tbody>
        <tr><td>1</td><td>Jane Doe, Mary Smith, John Smith</td><td>Opening</td><td>17 min</td><td>180</td></tr>
        </tbody></table></body></html>
        """
        let movieURL = URL(string: "https://www.example.test/title.rme/id=9")!
        guard let movie = try? shared.parseMovie(html: movieHTML, url: movieURL, definition: definition),
              let scene = movie.scenes.first else {
            assertionFailure("the movie page must parse a scene"); return
        }
        assert(scene.startsBefore == 180, "scene start bound must survive: \(scene.startsBefore ?? -1)")
        assert(scene.minutes == 17, "scene minutes must survive: \(scene.minutes ?? -1)")
        assert(scene.title == "Opening", "scene title must survive: \(scene.title ?? "nil")")
        assert(scene.femalePerformer == "Jane Doe", scene.femalePerformer)
        // The full women list is kept (John Smith is unmarked, so not counted
        // female here); detail carries the row as written.
        assert(scene.performers?.contains("Mary Smith") == true,
               "co-performer must not be dropped: \(scene.performers ?? [])")
        assert(scene.detail?.contains("John Smith") == true, "detail keeps the row as written")

        // A title carrying a year-like number must NOT be read as the release
        // year: the year cell (a bare year) wins over the title cell that
        // merely contains one, even under a loose "./td" year xpath.
        let embeddedYear = """
        <table id="titleresult"><tbody><tr>\
        <td class="sorting_1"><a href="https://www.example.test/title.rme/id=1">Studio 2069</a></td>\
        <td>2004</td><td>Example Video</td></tr></tbody></table>
        """
        let embeddedHits = shared.parseSearch(html: embeddedYear, definition: definition)
        assert(embeddedHits.count == 1 && embeddedHits[0].year == 2004,
               "the year cell must win over a year inside the title: \(embeddedHits.first?.year ?? -1)")

        // Query transforms are applied wherever the query is built — the same
        // helper the visible browser now uses, so a comma title can't return
        // zero results on one path and hits on the other.
        assert(transformedQuery(for: "Games, Gags, and Giggles 2", definition: definition)
               == "Games%20Gags%20and%20Giggles%202",
               transformedQuery(for: "Games, Gags, and Giggles 2", definition: definition))

        // The person page, markup shapes captured live: the biodata value is
        // a DIV for exactly one field where every other is a P, the label is
        // pretty-printed across three lines, and the filmography's first cell
        // is DataTables' decorated one.
        let personHTML = """
        <html><body><h1>Jane</h1>
        <img title="Photo of Jane" alt="Photo of Jane" src="https://www.example.test/graphics/headshots/jane_f_0001.jpg">
        <p class="bioheading">
                            Performer
                            AKA</p><div class="biodata">
        \t\tNo known aliases

        </div>
        <p class="bioheading">Birthday</p><p class="biodata"><a href="/calendar.asp?calmonth=11">November 23, 1979</a> (46 years old)</p>
        <p class="bioheading">Gender</p><p class="biodata">Woman</p>
        <p class="bioheading">Height</p><p class="biodata">No data</p>
        <table id="personal"><tbody>
        <tr class="odd"><td class="sorting_1"><a href="https://www.example.test/title.rme/id=0a1b2c3d">Sample Series 35: Opening Night</a></td><td>2000</td><td><a href="/distrib.rme/distrib=101/acme%2dvideo.htm">Acme Video</a></td><td><i>Sample</i></td><td class="text-center">&nbsp;</td><td class="text-center">&nbsp;</td></tr>
        <tr class="even"><td class="sorting_1"><a href="https://www.example.test/title.rme/id=0b2c3d4e">Adventures of Sample Man 4</a></td><td>2006</td><td><a href="/distrib.rme/distrib=102/example.htm">Example Enterprises</a></td><td></td><td class="text-center">&nbsp;</td><td class="text-center">&nbsp;</td></tr>
        </tbody></table></body></html>
        """
        let pageURL = URL(string: "https://www.example.test/person.rme/id=1")!
        guard let person = shared.parsePerson(html: personHTML, url: pageURL,
                                              definition: definition) else {
            assertionFailure("no person parsed"); return
        }
        assert(person.name == "Jane", person.name)
        assert(person.headshot?.hasSuffix("jane_f_0001.jpg") == true, person.headshot ?? "nil")
        assert(person.fact("Performer AKA") == "No known aliases",
               "a pretty-printed label and a div value are both real: \(person.fact("Performer AKA") ?? "nil")")
        assert(person.facts.contains { $0.label == "Gender" && $0.value == "Woman" })
        assert(person.fact("Height") == nil, "No data is not a value")
        assert(person.credits.count == 2, "\(person.credits.count) credits")
        let first = person.credits[0]
        assert(first.title == "Sample Series 35: Opening Night", first.title)
        assert(first.year == 2000)
        assert(first.distributor == "Acme Video", first.distributor ?? "nil")
        assert(first.notes == "Sample", first.notes ?? "nil")
        assert(first.url?.contains("title.rme") == true)
        assert(person.credits[1].notes == nil, "an empty notes cell is nil, not empty")

        // A relative link opens nothing and fails silently.
        assert(absolute("/person.rme/id=1", base: pageURL)
               == "https://www.example.test/person.rme/id=1")
        assert(absolute("https://www.example.test/person.rme/id=1", base: pageURL)
               == "https://www.example.test/person.rme/id=1")

        // A page with no name is a challenge page or an error, and must be
        // refused rather than stored as a performer with no name.
        assert(shared.parsePerson(html: "<html><body>Just a moment…</body></html>",
                                  url: pageURL, definition: definition) == nil)

        // A saved page names no host in a URL, but its markup is full of its
        // own hostname — the definition with the most host mentions wins,
        // and a page mentioning nobody matches nobody.
        let other = try? JSONDecoder().decode(ScraperDefinition.self, from: Data("""
        { "name": "Other", "hosts": ["elsewhere.test"] }
        """.utf8))
        let sniffed = Self.definition(
            forSavedPage: "<a href='https://www.example.test/x'>1</a>"
                + "<img src='https://cdn.example.test/y.jpg'> elsewhere.test",
            among: [other!, definition])
        assert(sniffed?.name == "TestSite", sniffed?.name ?? "nil")
        assert(Self.definition(forSavedPage: "<html>nothing familiar</html>",
                               among: [other!, definition]) == nil,
               "a page mentioning no known host must match nobody")
    }
}
#endif
