import Foundation

/// What each site said, read back out of `metadata.md`'s "## Sources" block.
///
/// The sections above Sources merge everything into one best answer, which is
/// what filenames come from. This reads the UNMERGED record — kept because
/// sources disagree in ways worth seeing, and because two of those
/// disagreements turn out to be useful rather than annoying: one performer
/// appearing as Kitty / Kitty Jung / Lil Miss Kitty is how you learn they are
/// aliases, and AdultEmpire's scene start times are a measurement nothing else
/// on the page provides.
struct SourceRecord {
    let name: String
    var fields: [String: String] = [:]
    var cast: [String] = []
    var scenes: [Scene] = []

    struct Scene {
        let number: Int
        var title: String = ""
        var performers: String = ""
        var minutes: Int = 0
        /// Upper bound on where this scene starts, in seconds into the title.
        var startsBefore: Int?
    }
}

enum SourceSections {

    /// Every source's own block, in the order they appear.
    static func parse(_ text: String) -> [SourceRecord] {
        guard let start = text.range(of: "\n## Sources\n") else { return [] }
        let rest = text[start.upperBound...]
        // Stops at the next top-level heading; Sources is not always last.
        let body = rest.range(of: "\n## ").map { String(rest[..<$0.lowerBound]) } ?? String(rest)

        var records: [SourceRecord] = []
        var current: SourceRecord?
        var inScenes = false

        for line in body.components(separatedBy: "\n") {
            if line.hasPrefix("### ") {
                if let current { records.append(current) }
                current = SourceRecord(name: String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces))
                inScenes = false
                continue
            }
            guard var record = current else { continue }
            if line.hasPrefix("  - ") {
                if inScenes, let scene = parseScene(String(line.dropFirst(4))) {
                    record.scenes.append(scene)
                }
            } else if line.hasPrefix("- ") {
                let entry = String(line.dropFirst(2))
                if entry.hasPrefix("Scenes:") {
                    inScenes = true
                } else {
                    inScenes = false
                    if let colon = entry.firstIndex(of: ":") {
                        let key = String(entry[..<colon]).trimmingCharacters(in: .whitespaces)
                        let value = String(entry[entry.index(after: colon)...])
                            .trimmingCharacters(in: .whitespaces)
                        if key == "Cast" {
                            record.cast = value.components(separatedBy: ";")
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }
                        } else {
                            record.fields[key] = value
                        }
                    }
                }
            }
            current = record
        }
        if let current { records.append(current) }
        return records
    }

    /// "Scene 1: Fashion with Passion — Leah, Tristan Seagal (17 min) [starts<=180s]"
    static func parseScene(_ line: String) -> SourceRecord.Scene? {
        guard let numberMatch = line.range(of: #"^Scene\s+(\d+)"#, options: .regularExpression),
              let number = Int(line[numberMatch].dropFirst(5).trimmingCharacters(in: .whitespaces))
        else { return nil }
        var scene = SourceRecord.Scene(number: number)
        var rest = String(line[numberMatch.upperBound...])

        if let bound = rest.range(of: #"\[starts<=(\d+)s\]"#, options: .regularExpression) {
            scene.startsBefore = Int(rest[bound].filter(\.isNumber))
            rest.removeSubrange(bound)
        }
        if let minutes = rest.range(of: #"\((\d+) min\)"#, options: .regularExpression) {
            scene.minutes = Int(rest[minutes].filter(\.isNumber)) ?? 0
            rest.removeSubrange(minutes)
        }
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
        // "<title> — <performers>", where either half can be absent.
        if let dash = rest.range(of: " — ") {
            scene.title = String(rest[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
            scene.performers = String(rest[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
        } else {
            scene.title = rest.trimmingCharacters(in: .whitespaces)
        }
        return scene
    }

    /// The record whose name contains `needle`, case-insensitively.
    static func record(named needle: String, in records: [SourceRecord]) -> SourceRecord? {
        records.first { $0.name.range(of: needle, options: .caseInsensitive) != nil }
    }
}

#if DEBUG
extension SourceSections {
    static func selfTest() {
        let sample = """
        # Night Shift 34

        ## Release
        - Title: Night Shift 34

        ## Sources
        ### Adult DVD Marketplace
        - Released: 04/2003
        - SKU: 49316
        - Cast: Marlee Danes; Kitty; Pat Myne
        ### AdultEmpire
        - Released: Apr 08 2003
        - Production Year: 2002
        - Runtime: 1 hrs. 26 mins.
        - Features: Interactive Menus; Slide Show; Behind the Scenes
        - Cast: Marlee Danes; Lil Miss Kitty; Pat Myne
        - Scenes:
          - Scene 1: Fashion with Passion — Leah, Tristan Seagal (17 min) [starts<=180s]
          - Scene 5: Dr. Strangelust — Lil Miss Kitty, Pat Myne (17 min) [starts<=4130s]

        ## Credits
        - Source Site: IAFD
        """
        let records = parse(sample)
        assert(records.count == 2, "\(records.map(\.name))")

        let adm = record(named: "Marketplace", in: records)
        assert(adm?.fields["Released"] == "04/2003")
        assert(adm?.fields["SKU"] == "49316")
        assert(adm?.cast == ["Marlee Danes", "Kitty", "Pat Myne"])
        assert(adm?.scenes.isEmpty == true)

        let empire = record(named: "AdultEmpire", in: records)
        // The disagreement is the whole point — both dates survive.
        assert(empire?.fields["Released"] == "Apr 08 2003")
        assert(empire?.fields["Production Year"] == "2002")
        assert(empire?.cast.contains("Lil Miss Kitty") == true)
        assert(empire?.scenes.count == 2)
        assert(empire?.scenes.first?.title == "Fashion with Passion")
        assert(empire?.scenes.first?.performers == "Leah, Tristan Seagal")
        assert(empire?.scenes.first?.minutes == 17)
        assert(empire?.scenes.first?.startsBefore == 180)
        assert(empire?.scenes.last?.number == 5, "numbers come from the line, not the order")
        assert(empire?.scenes.last?.startsBefore == 4130)

        // A section AFTER Sources is not swallowed into it.
        assert(records.last?.fields["Source Site"] == nil)
        // No Sources block is no records, not a crash.
        assert(parse("# X\n\n## Release\n- Title: X\n").isEmpty)
        // A scene line with only a title still parses.
        assert(parseScene("Scene 2: Just A Title")?.title == "Just A Title")
        assert(parseScene("not a scene") == nil)
    }
}
#endif
