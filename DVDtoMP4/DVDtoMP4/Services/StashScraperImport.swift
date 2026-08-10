import Foundation

/// Read a Stash CommunityScrapers `.yml` as one of our definitions.
///
/// Both formats are the same idea — XPath selectors with ordered regex
/// post-processing — so the translation is mechanical, which is what the
/// ScraperEngine header has claimed since it was written. This makes it true
/// at RUNTIME rather than through a converter, so a file from
/// github.com/stashapp/CommunityScrapers works as downloaded and upstream
/// fixes are a re-download rather than a re-translation.
///
/// Scope, measured rather than assumed. Of the 812 YAML scrapers in that repo,
/// 64 define a `group:`/`movie:` scraper — the rest describe scenes on tube and
/// VOD sites, which this app has no model for. 61 of those 64 are pure
/// `scrapeXPath`. Those are the ones this reads; anything else is skipped with
/// a reason rather than half-loaded.
enum StashScraperImport {

    /// Translate, or say why not.
    static func definition(fromYAML text: String) -> (ScraperDefinition?, String?) {
        guard let root = YAMLLite.parse(text), let top = root.map else {
            return (nil, "not YAML this reader understands")
        }
        guard let name = top["name"]?.string, !name.isEmpty else {
            return (nil, "no name:")
        }

        // Which xPathScraper describes a movie, and which entry point points
        // at it. Stash renamed movie -> group; both spellings are in the wild.
        let scrapers = top["xPathScrapers"]?.map ?? [:]
        let entries = (top["groupByURL"] ?? top["movieByURL"])?.asList ?? []
        guard !entries.isEmpty else { return (nil, "no groupByURL/movieByURL — not a movie scraper") }
        for entry in entries where (entry["action"]?.string ?? "scrapeXPath") != "scrapeXPath" {
            return (nil, "action \(entry["action"]?.string ?? "?") is not supported")
        }

        let scraperName = entries.compactMap { $0["scraper"]?.string }.first
        guard let scraperName, let body = scrapers[scraperName]?.map,
              var spec = (body["group"] ?? body["movie"])?.map else {
            return (nil, "no group:/movie: block in \(scraperName ?? "the named scraper")")
        }

        // `common:` declares $variables that the selectors below expand.
        var variables: [String: String] = [:]
        for (key, value) in body["common"]?.map ?? [:] where key.hasPrefix("$") {
            variables[key] = value.string ?? ""
        }

        // Cast comes off the SCENE scraper, not the group one.
        //
        // Measured, and it is the single most important thing about the
        // translation: across CommunityScrapers, not one `group:`/`movie:`
        // block carries Performers — Stash models a movie as a container and
        // hangs the people on its scenes. For a DVD those are the same people,
        // so a group scraper with no cast is a translation that silently drops
        // the field this app most needs, not a site that has no cast on it.
        if spec["Performers"] == nil {
            for (_, other) in scrapers {
                guard let scene = other["scene"]?.map, let performers = scene["Performers"] else { continue }
                spec["Performers"] = performers
                // That scraper's own $variables have to come with it, or its
                // selector expands to a literal "$root".
                for (key, value) in other["common"]?.map ?? [:] where key.hasPrefix("$") {
                    if variables[key] == nil { variables[key] = value.string ?? "" }
                }
                break
            }
        }

        let hosts = entries.flatMap { $0["url"]?.asList ?? [] }
            .compactMap { $0.string }
            .compactMap(host(from:))
        guard !hosts.isEmpty else { return (nil, "no url: to claim a host with") }

        var definition = ScraperDefinition(
            name: name,
            hosts: Array(Set(hosts)).sorted(),
            searchURL: searchURL(top),
            landingURL: nil,
            movie: movieSpec(spec, variables: variables),
            // Not a Stash key, but Stash ignores keys it doesn't know — so a
            // vendored community file can claim its place in the merge order
            // without stopping being a valid Stash file.
            priority: top["priority"]?.string.flatMap(Int.init))
        // A driver that has to click through an age gate maps onto the one
        // thing we already do for that: load a page first so the session
        // carries its cookie.
        if let click = top["driver"]?["clicks"]?.asList.first?["xpath"]?.string, !click.isEmpty {
            definition.landingURL = "https://" + (hosts.first ?? "")
        }
        // Not Stash keys either — Stash ignores what it doesn't know — so a
        // vendored community file can carry this app's display identity and
        // browser behavior without stopping being a valid Stash file.
        definition.slug = top["slug"]?.string
        definition.icon = top["icon"]?.string
        definition.summary = top["summary"]?.string
        definition.missingNote = top["missingNote"]?.string
        if let browser = top["browser"]?.map, !browser.isEmpty {
            definition.browser = .init(searchURL: browser["searchURL"]?.string,
                                       gateURL: browser["gateURL"]?.string,
                                       gateClickSelector: browser["gateClickSelector"]?.string,
                                       productPath: browser["productPath"]?.string,
                                       resultLinkSelector: browser["resultLinkSelector"]?.string)
        }
        return (definition, nil)
    }

    // MARK: - Pieces

    /// Stash lists hosts as URL SUBSTRINGS ("adultdvdmarketplace.com/dvd_view"),
    /// ours matches host suffixes, so everything from the first slash goes.
    static func host(from urlFragment: String) -> String? {
        var s = urlFragment
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        s = String(s.prefix { $0 != "/" && $0 != "?" })
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        return s.contains(".") ? s.lowercased() : nil
    }

    /// `queryURL: …search={}` becomes `…search={query}` — the only difference
    /// is the placeholder's spelling.
    static func searchURL(_ top: [String: YAMLLite.Node]) -> String? {
        for key in ["groupByName", "movieByName", "sceneByName"] {
            if let url = top[key]?.asList.first?["queryURL"]?.string, url.contains("{}") {
                return url.replacingOccurrences(of: "{}", with: "{query}")
            }
        }
        return nil
    }

    private static func movieSpec(_ spec: [String: YAMLLite.Node],
                                  variables: [String: String]) -> ScraperDefinition.MovieSpec {
        func field(_ key: String) -> ScraperDefinition.Field? {
            spec[key].flatMap { self.field(from: $0, variables: variables) }
        }
        var extras: [String: ScraperDefinition.Field] = [:]
        // Everything else worth keeping, under the label this app already uses
        // for it so the metadata writer needs no new cases.
        for (stash, ours) in [("Synopsis", "Description"), ("Details", "Description"),
                              ("Director", "Director"), ("Duration", "Duration"),
                              ("FrontImage", "Front Cover"), ("BackImage", "Back Cover"),
                              ("Code", "SKU"), ("Date", "Released"),
                              // Ours, not Stash's — a disc's own facts, which
                              // Stash has no field for because it catalogues
                              // streams. "Features" is the most useful: "Slide
                              // Show" and "Behind the Scenes" name the EXTRA
                              // TITLES a disc carries, before it is scanned.
                              ("Features", "Features"), ("Categories", "Category"),
                              ("ProductionYear", "Production Year"),
                              ("Discs", "Discs"), ("UPC", "UPC"),
                              ("NewPrice", "Lowest New Price"),
                              ("UsedPrice", "Lowest Used Price")] {
            if extras[ours] == nil, let found = field(stash) { extras[ours] = found }
        }
        if let tags = spec["Tags"]?["Name"].flatMap({ self.field(from: $0, variables: variables) }) {
            extras["Category"] = tags
        }

        var cast: ScraperDefinition.CastSpec?
        if let performers = spec["Performers"]?["Name"],
           let selector = selector(of: performers, variables: variables) {
            // Stash's performer selector already resolves to the name nodes,
            // so the row IS the name — "." reads the node's own text.
            cast = ScraperDefinition.CastSpec(rows: selector, name: ".")
        }

        // Scenes: NOT a standard Stash movie/group field (Stash hangs scenes
        // off its scene scraper, not the movie), so this reads a `Scenes:`
        // block in our own shape. Without it the engine carries no per-scene
        // timing and the Scene Ripper's "use these scenes" button can't offer
        // them — the capability has to survive the YAML import, not just exist
        // in the engine.
        var scenes: ScraperDefinition.SceneSpec?
        if let block = spec["Scenes"]?.map,
           let rows = block["rows"].flatMap({ selector(of: $0, variables: variables) }),
           let number = block["number"].flatMap({ selector(of: $0, variables: variables) }),
           let performers = block["performers"].flatMap({ selector(of: $0, variables: variables) }) {
            scenes = ScraperDefinition.SceneSpec(
                rows: rows, number: number, performers: performers,
                title: block["title"].flatMap { selector(of: $0, variables: variables) },
                minutes: block["minutes"].flatMap { selector(of: $0, variables: variables) },
                startsBefore: block["startsBefore"].flatMap { selector(of: $0, variables: variables) })
        }

        return ScraperDefinition.MovieSpec(
            title: field("Name") ?? field("Title"),
            // Stash dates are full dates; ours wants the year, and every
            // definition in the wild writes it as four consecutive digits.
            year: field("Date").map {
                ScraperDefinition.Field(xpath: $0.xpath, postProcess:
                    ($0.postProcess ?? []) + [.init(regex: #"^.*?(\d{4}).*$"#, with: "$1")])
            },
            studio: spec["Studio"]?["Name"]
                .flatMap { self.field(from: $0, variables: variables) }.map { [$0] },
            cast: cast,
            scenes: scenes,
            fields: extras.isEmpty ? nil : extras)
    }

    private static func field(from node: YAMLLite.Node,
                              variables: [String: String]) -> ScraperDefinition.Field? {
        guard let xpath = selector(of: node, variables: variables), !xpath.isEmpty else { return nil }
        return ScraperDefinition.Field(xpath: xpath, postProcess: steps(of: node))
    }

    /// A field is either a bare selector string or `{selector:, postProcess:}`.
    private static func selector(of node: YAMLLite.Node,
                                 variables: [String: String]) -> String? {
        let raw = node.string ?? node["selector"]?.string
        guard var xpath = raw else { return nil }
        for (name, value) in variables {
            xpath = xpath.replacingOccurrences(of: name, with: value)
        }
        return xpath
    }

    /// Only `replace` translates — it is ours exactly. `parseDate` is dropped
    /// deliberately: it takes a Go layout string, and the one thing this app
    /// wants out of a date is the year, which the regex above takes without
    /// needing to understand "Jan 02, 2006". The rest (map, subScraper,
    /// javascript, feetToCm) describe work this reader doesn't do.
    private static func steps(of node: YAMLLite.Node) -> [ScraperDefinition.Field.Step]? {
        let post = node["postProcess"]?.asList ?? []
        var out: [ScraperDefinition.Field.Step] = []
        for step in post {
            for pair in step["replace"]?.asList ?? [] {
                guard let regex = pair["regex"]?.string else { continue }
                out.append(.init(regex: regex, with: pair["with"]?.string ?? ""))
            }
        }
        return out.isEmpty ? nil : out
    }
}

#if DEBUG
extension StashScraperImport {
    /// Pinned to the real files, because the point of this reader is that
    /// upstream files work unchanged.
    static func selfTest() {
        // Host extraction: Stash gives URL substrings, we want hosts.
        assert(host(from: "adultdvdmarketplace.com/xcart/adult_dvd/dvd_view.php?adult_dvd_id=")
               == "adultdvdmarketplace.com")
        assert(host(from: "https://www.adultempire.com/") == "adultempire.com")
        assert(host(from: "streaming.iafd.com/") == "streaming.iafd.com")
        assert(host(from: "not-a-host") == nil)

        // The AdultDvdMarketPlace definition, verbatim from CommunityScrapers.
        let adm = """
        name: AdultDvdMarketPlace

        groupByURL:
          - action: scrapeXPath
            url:
              - adultdvdmarketplace.com/dvd_view
            scraper: movieScraper

        sceneByName:
          action: scrapeXPath
          queryURL: https://www.adultdvdmarketplace.com/xcart/adult_dvd/dvd_search.php?type=title&search={}
          scraper: sceneSearch

        xPathScrapers:
          movieScraper:
            group:
              Name: //meta[@property="og:title"]/@content
              Director: //span[contains(text(),"Director")]/following-sibling::a/text()
              Date:
                selector: //span[contains(text(),"Released")]/following-sibling::text()
                postProcess:
                  - parseDate: 01/2006
              Synopsis: //h3[contains(text(), "Description")]/following-sibling::p
              Studio:
                Name: //span[@itemprop="brand"]/text()
              FrontImage: //strong[contains(text(),"Large Front")]/parent::a/@href

        driver:
          useCDP: true
          clicks:
            - xpath: //a[contains(text(), "ENTER")]
        """
        let (parsed, why) = StashScraperImport.definition(fromYAML: adm)
        assert(why == nil, why ?? "")
        guard let definition = parsed else { assertionFailure("ADM yml did not translate"); return }
        assert(definition.name == "AdultDvdMarketPlace")
        assert(definition.hosts == ["adultdvdmarketplace.com"])
        assert(definition.searchURL?.contains("{query}") == true, "{} becomes {query}")
        assert(definition.searchURL?.contains("{}") == false)
        assert(definition.movie?.title?.xpath == #"//meta[@property="og:title"]/@content"#)
        assert(definition.movie?.studio?.first?.xpath == #"//span[@itemprop="brand"]/text()"#)
        assert(definition.movie?.fields?["Description"] != nil)
        assert(definition.movie?.fields?["Director"] != nil)
        assert(definition.movie?.fields?["Front Cover"] != nil)
        // A date becomes a year, whatever Go layout the file asked for.
        assert(definition.movie?.year?.postProcess?.last?.with == "$1")
        // An age-gate click becomes a landing URL — the thing we already do.
        assert(definition.landingURL == "https://adultdvdmarketplace.com")

        // Nested selector + postProcess replace, and $variable expansion.
        let withCommon = """
        name: T
        groupByURL:
          - action: scrapeXPath
            url: [example.com/video/]
            scraper: s
        xPathScrapers:
          s:
            common:
              $root: //div[@id="main"]
            group:
              Name: $root//h1
              Tags:
                Name: $root//a[@class="tag"]
              Performers:
                Name: $root//a[@class="star"]
              Duration:
                selector: $root//span[@class="len"]
                postProcess:
                  - replace:
                    - regex: "^Runtime: "
                      with: ""
        """
        let (t, tWhy) = StashScraperImport.definition(fromYAML: withCommon)
        assert(tWhy == nil, tWhy ?? "")
        assert(t?.movie?.title?.xpath == #"//div[@id="main"]//h1"#, "$root expanded")
        assert(t?.movie?.cast?.rows == #"//div[@id="main"]//a[@class="star"]"#)
        assert(t?.movie?.fields?["Category"] != nil, "Tags become Category")
        assert(t?.movie?.fields?["Duration"]?.postProcess?.first?.regex == "^Runtime: ")
        assert(t?.hosts == ["example.com"], "flow sequence [a] reads as a list")

        // A scene-only scraper is refused with a reason, not half-loaded.
        let sceneOnly = """
        name: SceneSite
        sceneByURL:
          - action: scrapeXPath
            url:
              - example.com/scene/
            scraper: s
        xPathScrapers:
          s:
            scene:
              Title: //h1
        """
        let (none, reason) = StashScraperImport.definition(fromYAML: sceneOnly)
        assert(none == nil && reason != nil)

        // So is a script-backed one — we run no code from a definition.
        let scripted = """
        name: Scripted
        groupByURL:
          - action: scrapeScript
            url:
              - example.com/v/
            script: [python, x.py]
        """
        assert(StashScraperImport.definition(fromYAML: scripted).0 == nil)
    }
}
#endif
