import Foundation

struct SceneCredit: Codable {
    let number: Int
    /// `var`, so a later pass can correct the lead without respelling every
    /// field through the memberwise init — a rebuild that silently drops any
    /// field added to this struct afterwards.
    var femalePerformer: String
    /// The whole breakdown entry as written ("Scene 3: Marlee Danes, Mark
    /// Wood") — `femalePerformer` is only its lead name, which is all the
    /// rip naming needs but not what a reader wants to see.
    var detail: String?
    /// Scene title from AdultEmpire or other enriching source.
    var title: String?
    /// Scene duration in minutes from AdultEmpire.
    var minutes: Int?
    /// Upper bound on scene start time in seconds, from AdultEmpire preview
    /// stills — the timestamp of the first still is when the scene begins
    /// (or earlier, if the fade-in hasn't cleared yet).
    var startsBefore: Int?
    /// Full per-scene cast from AdultEmpire, where `femalePerformer` is only
    /// the lead and all names matter for reference.
    var performers: [String]?

    /// Everybody the source credited to this scene, in credited order.
    ///
    /// `performers` is the women — the half a rip is named from. `detail` is
    /// the row as written, men included, which is what a reader wants to see.
    /// Splitting that row was being done in three places with three slightly
    /// different rules; this is the one.
    var creditedNames: [String] {
        guard let detail, !detail.isEmpty else {
            return performers ?? (femalePerformer.isEmpty ? [] : [femalePerformer])
        }
        // Strip a leading "Scene N:" label — the row's position is its number.
        var body = detail
        if let colon = detail.range(of: ": "),
           detail[..<colon.lowerBound].lowercased().hasPrefix("scene") {
            body = String(detail[colon.upperBound...])
        }
        let names = body.components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return names.isEmpty ? (performers ?? []) : names
    }

    enum CodingKeys: String, CodingKey {
        case number
        case femalePerformer = "female_performer"
        case detail
        case title
        case minutes
        case startsBefore = "starts_before"
        case performers
    }
}

/// One credited performer, gendered by the castbox link on the movie page
/// (`/gender=f/` vs `/gender=m/`) or the `_m_` headshot-filename marker.
struct Performer: Codable, Hashable {
    let name: String
    let female: Bool
    /// Castbox headshot URL — downloaded once into the PerformerStore.
    var headshot: String?
    /// Their IAFD page (`person.rme/id=<uuid>`).
    ///
    /// Every movie page already links it from each castbox; the parser read
    /// those anchors purely to sniff gender out of the URL and threw the URL
    /// itself away. Keeping it means "show me this person on IAFD" costs no
    /// lookup, no search, and no second guess at which of three people with
    /// the same name it is — the page said which.
    var iafd: String?
}

struct MovieMetadata: Codable {
    let title: String
    let year: Int
    let studio: String?
    let scenes: [SceneCredit]
    /// The full credited cast, both genders — stored hidden in metadata.md
    /// and offered by the Scene Ripper's performer dropdowns.
    var allPerformers: [Performer] = []
    /// The IAFD movie page this came from.
    var sourceURL: String?
    /// Extra labelled values a scraper definition collected (Released, SKU,
    /// UPC, Director…). Site-specific, so it stays a loose bag rather than
    /// growing this struct per site.
    var fields: [String: String] = [:]
    /// Name of the scrapers/ definition that produced this, when one did —
    /// nil means the built-in fallback parser handled the page.
    var scraperName: String?

    /// Scenes that can actually NAME a rip.
    ///
    /// `scenes` is the merged list, and AdultEmpire fills it in when IAFD
    /// brought nothing — sometimes with no performer at all. Six anonymous
    /// rows look exactly like a finished breakdown to anything that counts
    /// them, and counting them is what Organize did: Coastline 5 got six
    /// nameless AE rows, was judged complete, and IAFD was never searched.
    /// A search that would have returned one exact hit.
    ///
    /// The breakdown's job is the names. Rows without them are a scene COUNT,
    /// which is a different and much cheaper fact.
    var namedScenes: [SceneCredit] { scenes.filter { !$0.femalePerformer.isEmpty } }

    /// Is there a breakdown worth having? The one question every "should I go
    /// looking for metadata" decision should be asking.
    var hasUsableBreakdown: Bool { !namedScenes.isEmpty }
}

/// A candidate movie returned by IAFD title search (results.asp page).
struct ScraperSearchResult: Codable, Identifiable {
    var id: String { url }
    let title: String
    let year: Int?
    let url: String
}
