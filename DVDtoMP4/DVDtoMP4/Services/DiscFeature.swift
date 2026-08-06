import Foundation

/// What AdultEmpire's "Features" list means for a disc.
///
/// The list is the back of the box: "Interactive Menus, Chapter Selection,
/// Slide Show, Previews, Cast List, Behind the Scenes". Three of those name
/// TITLES that will be on the disc, which is a thing this app otherwise asks a
/// person to work out by opening each title and looking at it. If the box says
/// Slide Show, the disc has a slide show, and the title that turns out to be
/// one can be marked without anybody guessing.
///
/// Deliberately three buckets, not two. `mapped` drives the app; `ignored` is
/// vocabulary we have SEEN and decided isn't a title (a cast list is a menu
/// page, not something to rip); `unknown` is genuinely new wording, recorded so
/// the vocabulary can be extended from evidence rather than imagination — see
/// `FeatureVocabulary`.
enum DiscFeature {

    /// Feature wording → the title category it predicts.
    ///
    /// Matched on a normalised form (lowercased, punctuation dropped) because
    /// the same feature is printed a dozen ways across studios.
    static let mapping: [String: TitleCategory] = [
        "interactive menus": .menu,
        "menus": .menu,
        "animated menus": .menu,
        "scene selection": .menu,

        "slide show": .slideshow,
        "slideshow": .slideshow,
        "photo gallery": .slideshow,
        "photo slideshow": .slideshow,
        "still gallery": .slideshow,
        "photo album": .slideshow,

        "previews": .trailer,
        "preview": .trailer,
        "trailers": .trailer,
        "bonus trailers": .trailer,
        "trailer vault": .trailer,

        "behind the scenes": .bts,
        "behind-the-scenes": .bts,
        "bts": .bts,
        "behind the scenes footage": .bts,

        "interviews": .interview,
        "interview": .interview,
        "cast interviews": .interview,
    ]

    /// Seen, understood, and not a title. Kept explicit so the unknown list
    /// stays meaningful — without this, every disc would "discover" Cast List
    /// and Chapter Selection again and the report would be noise.
    static let ignored: Set<String> = [
        "web site information", "website information", "web site info",
        "int tel sex", "int. tel. sex", "telephone sex", "1-800 numbers",
        "cast list", "chapter selection", "chapter search", "chapter index",
        "dvd-rom features", "dvdrom features", "photo printing",
        "director's profile", "directors profile",
    ]

    /// Punctuation and case vary constantly; the words don't.
    static func normalise(_ feature: String) -> String {
        feature.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9 ]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// A performer's or director's own bonus page — "Clive McLean's Profile".
    /// Recognised as a PATTERN because the name changes every disc, and it
    /// would otherwise be a new unknown on every single import.
    static func isPersonalProfile(_ normalised: String) -> Bool {
        normalised.hasSuffix(" profile") || normalised.hasSuffix(" biography")
    }

    struct Reading {
        /// Title categories the disc is expected to carry.
        var expected: [TitleCategory] = []
        /// Understood, and not a title.
        var ignored: [String] = []
        /// Wording nothing recognises — worth looking at after a few discs.
        var unknown: [String] = []
    }

    static func read(_ features: [String]) -> Reading {
        var reading = Reading()
        var seen = Set<TitleCategory>()
        for feature in features {
            let key = normalise(feature)
            guard !key.isEmpty else { continue }
            if let category = mapping[key] {
                if seen.insert(category).inserted { reading.expected.append(category) }
            } else if ignored.contains(key) || isPersonalProfile(key) {
                reading.ignored.append(feature)
            } else {
                reading.unknown.append(feature)
            }
        }
        return reading
    }

    /// Split a Features value as the scrapers deliver it — one blob with
    /// `<br>`-separated items, which arrives as newlines or as a run-together
    /// string once tags are stripped.
    static func split(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: "\n\r;,•|"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

/// Every feature wording seen, and how often.
///
/// The point is to stop guessing what studios write on their boxes. After a
/// handful of organizes this file answers "what else has AdultEmpire sent?"
/// with data, and anything that turns out to matter gets added to
/// `DiscFeature.mapping` — a vocabulary grown from evidence.
///
/// In Application Support, not the library: it is about this Mac's learning,
/// not about any one project.
enum FeatureVocabulary {
    struct Entry: Codable {
        var count: Int
        var examples: [String]      // project names, capped
    }

    private static let lock = NSLock()

    static var fileURL: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("DVDtoMP4", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("disc-features.json")
    }

    static func all() -> [String: Entry] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Record what a disc listed. Everything is counted, mapped or not — the
    /// counts are what say whether a wording is worth a rule.
    static func record(_ features: [String], project: String) {
        guard !features.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var table = all()
        for feature in features {
            let key = DiscFeature.normalise(feature)
            guard !key.isEmpty else { continue }
            var entry = table[key] ?? Entry(count: 0, examples: [])
            entry.count += 1
            if entry.examples.count < 5, !entry.examples.contains(project) {
                entry.examples.append(project)
            }
            table[key] = entry
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(table) { try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Wordings nothing maps or ignores yet, commonest first — the report.
    static func unrecognised() -> [(feature: String, count: Int, examples: [String])] {
        all().filter { key, _ in
            DiscFeature.mapping[key] == nil && !DiscFeature.ignored.contains(key)
                && !DiscFeature.isPersonalProfile(key)
        }
        .map { ($0.key, $0.value.count, $0.value.examples) }
        .sorted { ($0.count, $1.feature) > ($1.count, $0.feature) }
    }
}

#if DEBUG
extension DiscFeature {
    static func selfTest() {
        // The real list off Night Shift 34's AdultEmpire page.
        let barelyLegal = ["Interactive Menus", "Chapter Selection", "Slide Show", "Previews",
                           "Cast List", "Clive McLean's Profile", "Behind the Scenes",
                           "Int. Tel. Sex", "Web Site Information"]
        let reading = read(barelyLegal)
        assert(reading.expected == [.menu, .slideshow, .trailer, .bts], "\(reading.expected)")
        // The two named as never interesting, plus the ones we've decided are
        // menu pages rather than titles.
        assert(reading.ignored.contains("Web Site Information"))
        assert(reading.ignored.contains("Int. Tel. Sex"))
        assert(reading.ignored.contains("Cast List"))
        assert(reading.ignored.contains("Chapter Selection"))
        // A director's own page is a pattern, not a wording — otherwise every
        // disc reports a brand-new unknown.
        assert(reading.ignored.contains("Clive McLean's Profile"))
        assert(reading.unknown.isEmpty, "\(reading.unknown)")

        // Punctuation and case never decide anything.
        assert(normalise("Behind-the-Scenes") == "behind the scenes")
        assert(normalise("Int. Tel. Sex") == "int tel sex")
        assert(read(["SLIDESHOW"]).expected == [.slideshow])

        // Genuinely new wording is reported, not swallowed.
        let novel = read(["Bloopers", "Slide Show"])
        assert(novel.unknown == ["Bloopers"])
        assert(novel.expected == [.slideshow])

        // One category, however many wordings claim it.
        assert(read(["Previews", "Trailers"]).expected == [.trailer])

        // The blob the scraper actually returns.
        assert(split("Interactive Menus\nSlide Show\nPreviews").count == 3)
        assert(split("").isEmpty)
    }
}
#endif
