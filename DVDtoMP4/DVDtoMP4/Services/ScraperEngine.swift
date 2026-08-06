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
    /// Marketplace match feeds the IAFD lookup the exact title to search for.
    /// Absent sorts last, alphabetically, so a dropped-in definition appears
    /// without having to claim a rank.
    var priority: Int?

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
    }

    struct CastSpec: Codable {
        /// One node per credited performer.
        let rows: String
        let name: String
        var headshot: String?
        /// Substrings that mark a row male.
        var maleMarkers: [String]?
        /// Substrings that mark a row female. A row matching NEITHER list is
        /// unknown, not female — IAFD headshots often carry no marker at all
        /// ("MrMarcus.jpg"), and reading those as female put men in the cast.
        /// Unknowns are settled by who leads a scene breakdown.
        var femaleMarkers: [String]?
    }

    struct SceneSpec: Codable {
        let rows: String
        let number: String
        let performers: String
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

final class ScraperEngine {
    static let shared = ScraperEngine()

    private var cached: [ScraperDefinition]?

    /// Where definitions come from, in priority order: the user's own folder
    /// first so a local edit beats the shipped copy.
    static func searchPaths() -> [URL] {
        var paths: [URL] = []
        if let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first {
            paths.append(support.appendingPathComponent("DVDtoMP4/scrapers", isDirectory: true))
        }
        if let resources = Bundle.main.resourceURL {
            // Either layout: a real scrapers/ folder in the bundle, or the
            // definitions copied flat alongside the other resources.
            paths.append(resources.appendingPathComponent("scrapers", isDirectory: true))
            paths.append(resources)
        }
        // Dev checkout: repo root next to the .app, then whatever the user set
        // as their tools directory. No hardcoded clone path — see toolRoots.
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
                let ext = file.pathExtension.lowercased()
                var definition: ScraperDefinition?
                if ext == "json" {
                    definition = (try? Data(contentsOf: file)).flatMap {
                        try? JSONDecoder().decode(ScraperDefinition.self, from: $0)
                    }
                } else if ext == "yml" || ext == "yaml" {
                    // A Stash CommunityScrapers definition, read as downloaded.
                    // Anything this reader can't honour is skipped WITH its
                    // reason rather than half-loaded — a scraper that silently
                    // lost its cast selector is worse than one that isn't there.
                    guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                    let (parsed, why) = StashScraperImport.definition(fromYAML: text)
                    if let why { skipped.append((file.lastPathComponent, why)) }
                    definition = parsed
                }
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

    func definition(for url: URL) -> ScraperDefinition? {
        guard let host = url.host?.lowercased() else { return nil }
        return definitions().first { definition in
            definition.hosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }

    // MARK: - Parsing

    /// Scrape a movie page with whichever definition claims its host.
    /// Returns nil when no definition matches — the caller falls back.
    func parseMovie(html: String, url: URL) throws -> MovieMetadata? {
        guard let definition = definition(for: url), let spec = definition.movie else { return nil }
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
                cast.append(Performer(name: name, female: !male, headshot: headshot))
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
                scenes.append(SceneCredit(number: number, femalePerformer: female))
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
                                headshot: performer.headshot)
                : performer
        }
        return MovieMetadata(title: title, year: year ?? 0, studio: studio, scenes: scenes,
                            allPerformers: settled, sourceURL: url.absoluteString, fields: extras,
                            scraperName: definition.name)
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
