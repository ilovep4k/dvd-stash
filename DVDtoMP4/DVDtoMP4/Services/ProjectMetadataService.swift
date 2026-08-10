import Foundation

// Reads and writes the project's metadata.md in the organize-dvd-collection
// scraper's format (# Title / ## Release / ## Cast / ## IAFD / ## Provenance).
// The cardinal rule from that skill applies here: NEVER rewrite an existing
// metadata.md — an existing file may only gain an appended IAFD block, and a
// file that already has one is left untouched.
final class ProjectMetadataService {

    enum MetadataError: LocalizedError {
        case alreadyHasCredits(URL)
        case noCreditsSection(URL)

        var errorDescription: String? {
            switch self {
            case .alreadyHasCredits(let url):
                "\(url.lastPathComponent) already has an IAFD section — left untouched"
            case .noCreditsSection(let url):
                "\(url.lastPathComponent) has no credits section to edit — run a lookup first"
            }
        }
    }

    // MARK: - The scraped-credits section

    /// Heading for scraped cast/scene data. Deliberately says nothing about
    /// which site produced it — the site is a `- Source Site:` value inside.
    static let creditsSection = "## Credits"

    /// `fields` key prefixes. The UI enumerates keys with these prefixes rather
    /// than asking for a named site, which is what lets a build that has never
    /// heard of a site still render its link and its rename option.
    static let sourceLinkPrefix = "source:"
    static let sourceTitlePrefix = "title:"

    /// Labels carrying "what the listing calls this release". The first is
    /// current; the rest are what earlier writers emitted and are read forever.
    static let sourceTitleLabels = ["Source Title", "Marketplace Title"]

    /// Headings written before the section was made source-neutral. Read
    /// forever: every project already on disk uses one of these, and this app
    /// never rewrites an existing metadata.md.
    static let legacyCreditsSections = ["## IAFD"]

    /// True for the credits heading in any spelling, current or legacy.
    static func isCreditsHeading(_ line: String) -> Bool {
        let head = line.trimmingCharacters(in: .whitespaces).lowercased()
        return head == creditsSection.lowercased()
            || legacyCreditsSections.contains { head == $0.lowercased() }
    }

    /// Where the credits section starts, whichever heading it uses.
    static func creditsSectionRange(in text: String) -> Range<String.Index>? {
        for heading in [creditsSection] + legacyCreditsSections {
            if let found = text.range(of: heading) { return found }
        }
        return nil
    }

    /// Project folder for a video file: hop out of Scenes/ or Exported/.
    static func projectFolder(forVideo url: URL) -> URL {
        let parent = url.deletingLastPathComponent()
        return ["scenes", "exported"].contains(parent.lastPathComponent.lowercased())
            ? parent.deletingLastPathComponent()
            : parent
    }

    // MARK: - Read

    /// Parse metadata.md just enough to seed the app: title, year, studio, and
    /// per-scene performers from the IAFD section. Tolerant of hand edits.
    /// Parsed metadata.md per project. The DVD page reads this five times per
    /// render — release facts, cast, breakdown, rename menu, scene plan — and
    /// every one was a fresh SMB read plus a re-parse, on the main thread,
    /// while the page re-renders continuously during an import. Every writer
    /// in this app invalidates, so the only staleness window is somebody
    /// editing the file in another app.
    private static var parsed: [URL: MovieMetadata?] = [:]
    /// Raw metadata.md text, memoized alongside the parsed form. hasContribution
    /// scans provenance lines the MovieMetadata parse drops, so it needs the
    /// text — and it is called per site per keystroke from the Find Metadata
    /// chooser, where an uncached SMB re-read on every keystroke was the cost.
    private static var rawText: [URL: String?] = [:]
    private static let parsedLock = NSLock()

    static func invalidate(_ projectFolder: URL) {
        parsedLock.lock(); defer { parsedLock.unlock() }
        parsed.removeValue(forKey: projectFolder)
        rawText.removeValue(forKey: projectFolder)
    }

    /// metadata.md's text, cached and invalidated by `invalidate`. No snapshot
    /// means "don't know", so a miss reads the file — a stale cache can only
    /// fail to be fast, never report the wrong answer, because every writer
    /// calls invalidate.
    private static func cachedText(_ projectFolder: URL) -> String? {
        parsedLock.lock()
        if let hit = rawText[projectFolder] { parsedLock.unlock(); return hit }
        parsedLock.unlock()
        let text = try? String(contentsOf: ProjectLayout.metadataMarkdown(of: projectFolder),
                               encoding: .utf8)
        parsedLock.lock()
        rawText[projectFolder] = text
        parsedLock.unlock()
        return text
    }

    /// Has this source already written into the project's metadata.md?
    ///
    /// Answered from the file's OWN provenance lines rather than by guessing
    /// from which sections exist, because the sections are shared: a release
    /// lookup and a credits lookup both land in the same file, and "## Cast
    /// exists" says nothing about who put it there. Each writer stamps its
    /// name in one of three shapes, so all three are checked:
    ///
    ///     - Source Site: IAFD
    ///     - Artwork source: Adult DVD Marketplace
    ///     - Adult DVD Marketplace: fields, cast, and local artwork
    static func hasContribution(from source: String, projectFolder: URL) -> Bool {
        guard let text = cachedText(projectFolder) else { return false }
        let name = source.lowercased()
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces).lowercased()
            // A section named after the source counts too. Files written
            // before the credits section was renamed use "## IAFD" and carry
            // no Source Site line at all — 17 of the 38 in this library — so
            // checking only the newer stamp reported them as never matched.
            //
            // "### AdultEmpire" as well: a source's own block under
            // "## Sources" is three hashes, and a page scraped for its scene
            // list alone leaves that block with no Provenance line beside it.
            if line == "## \(name)" || line == "### \(name)" { return true }
            guard line.hasPrefix("- ") else { continue }
            let body = String(line.dropFirst(2))
            if body.hasPrefix("source site: \(name)") { return true }
            if body.hasPrefix("artwork source: \(name)") { return true }
            if body.hasPrefix("\(name):") { return true }
        }
        return false
    }

    /// Did a scene breakdown land? That is the half rip naming depends on, and
    /// a source can match a title while still bringing no scenes — or bring
    /// rows that name nobody, which is not the same thing as a breakdown.
    static func hasSceneBreakdown(projectFolder: URL) -> Bool {
        read(projectFolder: projectFolder)?.hasUsableBreakdown ?? false
    }

    static func read(projectFolder: URL) -> MovieMetadata? {
        #if DEBUG
        _ = legacyFormatSelfTest
        _ = adultEmpireScenesSelfTest
        _ = perSourceTitlesSelfTest
        #endif
        parsedLock.lock()
        if let hit = parsed[projectFolder] { parsedLock.unlock(); return hit }
        parsedLock.unlock()
        let meta = parse(projectFolder: projectFolder)
        parsedLock.lock()
        parsed[projectFolder] = meta
        parsedLock.unlock()
        return meta
    }

    private static func parse(projectFolder: URL) -> MovieMetadata? {
        let file = ProjectLayout.metadataMarkdown(of: projectFolder)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return parse(text: text)
    }

    /// Split out from the file read so the legacy-format self-test can run it.
    static func parse(text: String) -> MovieMetadata? {
        var title = ""
        var year = 0
        var studio: String?
        var scenes: [SceneCredit] = []
        var allPerformers: [Performer] = []
        var sourceURL: String?
        var fields: [String: String] = [:]
        var inScenes = false
        // The visible "## Cast" list — the fallback for files written before
        // the hidden gendered all-performers line existed.
        var visibleCast: [String] = []
        var inCast = false
        var inCredits = false
        // Attributed to sites after the whole file is read: a section's title
        // line comes before its Source URL, so the site isn't known yet.
        var creditsTitle: String?
        var creditsSite: String?
        var releaseTitle: String?
        var sourceLinks: [(site: String?, url: String, inCredits: Bool)] = []

        // AdultEmpire scenes parsed from ## Sources → ### AdultEmpire section.
        var adultEmpireScenes: [Int: (title: String?, minutes: Int?, startsBefore: Int?, performers: [String])] = [:]
        var inAdultEmpire = false
        var inSourcesSection = false
        var inAdultEmpireScenes = false

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                inCast = line.lowercased() == "## cast"
                inCredits = Self.isCreditsHeading(line)
                inSourcesSection = line.lowercased() == "## sources"
                inAdultEmpire = false
                inAdultEmpireScenes = false
                inScenes = false
            } else if line.hasPrefix("### ") && inSourcesSection {
                // Under ## Sources, look for ### AdultEmpire subsection.
                inAdultEmpire = line.lowercased() == "### adultempire"
                inAdultEmpireScenes = false
            } else if inCredits, line.hasPrefix("- Title: ") {
                // The source's own name for the movie — the "# Title" heading
                // is only ever the folder name. Attributed to a site below,
                // once the section's Source URL has been read.
                creditsTitle = String(line.dropFirst("- Title: ".count))
            } else if inCredits, line.hasPrefix("- Source Site: ") {
                creditsSite = String(line.dropFirst("- Source Site: ".count))
            } else if !inCredits, let label = Self.sourceTitleLabels.first(where: { line.hasPrefix("- \($0): ") }) {
                // The store/index listing title, outside the credits section.
                releaseTitle = String(line.dropFirst("- \(label): ".count))
            } else if inCast, line.hasPrefix("- ") {
                let name = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, !visibleCast.contains(name) { visibleCast.append(name) }
            }
            if raw.hasPrefix("# "), title.isEmpty {
                title = String(raw.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("- Year: "), year == 0 {
                year = Int(line.dropFirst("- Year: ".count).prefix(4)) ?? 0
            } else if line.hasPrefix("- Studio: ") {
                studio = String(line.dropFirst("- Studio: ".count))
                fields["Studio"] = studio
            } else if let label = Self.releaseFields.first(where: { line.hasPrefix("- \($0): ") }) {
                // Release/Classification facts the detail pane shows.
                fields[label] = String(line.dropFirst("- \(label): ".count))
            } else if line.hasPrefix("- Source: ") {
                // Whichever site wrote it. The installed scrapers claim hosts,
                // so this stays correct for sites this build has never heard
                // of — no site name is compiled in.
                let url = String(line.dropFirst("- Source: ".count))
                let site = URL(string: url)
                    .flatMap { ScraperEngine.shared.definition(for: $0)?.name }
                sourceLinks.append((site: site, url: url, inCredits: inCredits))
                if inCredits { sourceURL = url }
            } else if line.hasPrefix("<!-- all-performers: ") {
                let body = line.dropFirst("<!-- all-performers: ".count)
                    .replacingOccurrences(of: " -->", with: "")
                allPerformers = body.components(separatedBy: "; ").compactMap { pair in
                    let parts = pair.components(separatedBy: "|")
                    guard let name = parts.first?.trimmingCharacters(in: .whitespaces),
                          !name.isEmpty else { return nil }
                    return Performer(name: name, female: parts.count < 2 || parts[1] != "m")
                }
            } else if line == "- Scenes:" {
                // Track which section we're in when we encounter "- Scenes:"
                if inCredits {
                    inScenes = true
                } else if inAdultEmpire {
                    inAdultEmpireScenes = true
                }
            } else if inScenes {
                if raw.hasPrefix("  - ") {
                    // IAFD format: "  - {scene title}: {performers}" — performers after the last ": "
                    let entry = String(raw.dropFirst(4))
                    let performers: String
                    if let sep = entry.range(of: ": ", options: .backwards) {
                        performers = String(entry[sep.upperBound...])
                    } else if entry.hasSuffix(":") {
                        // "  - Scene 1:" — a row that credits nobody. There is
                        // no ": " to split on, so the whole entry fell through
                        // and the LABEL became the cast: a scene performed by
                        // someone called "Scene 1:". Latent for as long as only
                        // the lead name was kept; now that a non-empty cast
                        // stops AdultEmpire filling in, it also cost the
                        // fallback.
                        performers = ""
                    } else {
                        performers = entry
                    }
                    // ALL the names on the row, in credited order. Keeping only
                    // the first is why "Jane, Mary Smith, John Doe-Lee"
                    // read as a scene belonging to Jane and left Mary Smith
                    // credited to no scene at all. The men are dropped further
                    // down, once the gendered all-performers line has been read
                    // — it lives at the END of the file, so it isn't known yet.
                    let names = performers
                        .components(separatedBy: CharacterSet(charactersIn: ";,"))
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    // nil, not [], when nobody is credited — that is the state
                    // the AdultEmpire merge below tests for.
                    scenes.append(SceneCredit(number: scenes.count + 1,
                                              femalePerformer: names.first ?? "",
                                              detail: entry,
                                              performers: names.isEmpty ? nil : names))
                } else if !raw.hasPrefix("  ") && !line.isEmpty {
                    inScenes = false
                }
            } else if inAdultEmpireScenes, raw.hasPrefix("  - ") {
                // AdultEmpire format under ### AdultEmpire:
                // "  - Scene 1: Title — performer1, performer2 (10 min) [starts<=180s]"
                let entry = String(raw.dropFirst(4))
                guard let sceneMatch = entry.range(of: "Scene ", options: .caseInsensitive) else { continue }
                let afterScene = entry[sceneMatch.upperBound...]

                // Extract scene number (digits before : or —)
                var sceneNumStr = ""
                for char in afterScene {
                    if char.isNumber { sceneNumStr.append(char) }
                    else { break }
                }
                guard let sceneNum = Int(sceneNumStr) else { continue }

                // Find the title (after ": " and before " — " or end)
                var sceneTitle: String?
                var scenePerformers: [String] = []
                var sceneMinutes: Int?
                var sceneStartsBefore: Int?

                // Minutes and the starts<= bound come off the WHOLE entry.
                //
                // They used to be read inside the `": "` branch, so a row with
                // no scene TITLE — which is most of them, and all six of Nice
                // Rack 5's — parsed to a bare scene number and dropped both.
                // The starts<= bound is AdultEmpire's own measurement from its
                // preview-still timecodes, and the only upper bound the ripper
                // has on where a scene begins; losing it silently is losing the
                // whole reason that section is scraped.
                if let match = entry.range(of: "(\\d+)\\s*min", options: .regularExpression) {
                    sceneMinutes = Int(entry[match].replacingOccurrences(
                        of: "[^0-9]", with: "", options: .regularExpression))
                }
                if let match = entry.range(of: "\\[starts<=([0-9]+)s\\]", options: .regularExpression) {
                    sceneStartsBefore = Int(entry[match].replacingOccurrences(
                        of: "[^0-9]", with: "", options: .regularExpression))
                }

                // Three shapes in this library, and only the first had a colon:
                //   "Scene 1: Title — A, B (18 min) [starts<=260s]"
                //   "Scene 1 — A, B (18 min) [starts<=260s]"   no title
                //   "Scene 6 (24 min) [starts<=7040s]"         neither
                let hasTitle = entry.range(of: ": ")
                let body = hasTitle.map { String(entry[$0.upperBound...]) }
                    ?? String(afterScene.drop(while: { $0 == " " }).drop(while: \.isNumber))
                if let dash = body.range(of: " — ") {
                    if hasTitle != nil {
                        sceneTitle = String(body[..<dash.lowerBound])
                            .trimmingCharacters(in: .whitespaces)
                    }
                    let names = body[dash.upperBound...]
                    let upToMinutes = names.range(of: " (").map { names[..<$0.lowerBound] } ?? names[...]
                    scenePerformers = String(upToMinutes)
                        .components(separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                } else if hasTitle != nil {
                    // Title only, no cast after it.
                    sceneTitle = body.components(separatedBy: " ").first
                }

                adultEmpireScenes[sceneNum] = (title: sceneTitle, minutes: sceneMinutes, startsBefore: sceneStartsBefore, performers: scenePerformers)
            } else if inAdultEmpireScenes, !raw.hasPrefix("  ") && !line.isEmpty {
                // End of AdultEmpire scenes subsection (non-indented line)
                inAdultEmpireScenes = false
            }
        }

        // IAFD is the BASELINE for the breakdown; AdultEmpire enriches it.
        //
        // The two sources know different things, and which one wins has to be
        // decided per field rather than per source. AE alone has the timings —
        // its preview stills are named with their timecode, which is where
        // `startsBefore` comes from, and IAFD has nothing like it. IAFD alone
        // reliably has the per-scene CAST, which is what a rip is named from.
        // Letting AE win outright overwrote a scene's real cast with AE's,
        // which for these discs is often a couple of male names or nothing.
        if !adultEmpireScenes.isEmpty {
            // AE only becomes the breakdown when IAFD brought none at all.
            if scenes.isEmpty && !adultEmpireScenes.isEmpty {
                scenes = adultEmpireScenes.sorted { $0.key < $1.key }.enumerated().map { index, entry in
                    let femalePerformer = entry.value.performers.first ?? ""
                    return SceneCredit(
                        number: entry.key,
                        femalePerformer: femalePerformer,
                        detail: nil,
                        title: entry.value.title,
                        minutes: entry.value.minutes,
                        startsBefore: entry.value.startsBefore,
                        performers: entry.value.performers
                    )
                }
            } else {
                // Merge: enrich IAFD scenes with AE data, and add any extra AE scenes.
                for i in 0..<scenes.count {
                    if let aeData = adultEmpireScenes[scenes[i].number] {
                        // AE's own facts, which IAFD does not carry.
                        scenes[i].title = aeData.title ?? scenes[i].title
                        scenes[i].minutes = aeData.minutes ?? scenes[i].minutes
                        scenes[i].startsBefore = aeData.startsBefore ?? scenes[i].startsBefore
                        // The cast stays IAFD's. AE fills in only where IAFD
                        // credited nobody for that scene.
                        if scenes[i].performers?.isEmpty != false {
                            scenes[i].performers = aeData.performers
                        }
                    }
                }
                // Add AE scenes that IAFD doesn't have (measured: AE has 5, IAFD has 4).
                let creditsNumbers = Set(scenes.map { $0.number })
                for (aeNum, aeData) in adultEmpireScenes.sorted(by: { $0.key < $1.key }) {
                    if !creditsNumbers.contains(aeNum) {
                        let femalePerformer = aeData.performers.first ?? ""
                        scenes.append(SceneCredit(
                            number: aeNum,
                            femalePerformer: femalePerformer,
                            detail: nil,
                            title: aeData.title,
                            minutes: aeData.minutes,
                            startsBefore: aeData.startsBefore,
                            performers: aeData.performers
                        ))
                    }
                }
                // Re-sort by number since we may have added scenes out of order.
                scenes.sort { $0.number < $1.number }
            }
        }

        // Attribute what was collected to whichever sites produced it. Keys are
        // prefixed so the UI can enumerate them: it renders one link pill and
        // one rename option per source it finds, without knowing any site's
        // name at compile time.
        for link in sourceLinks {
            let name = link.site ?? (link.inCredits ? "Credits" : "Source")
            fields[Self.sourceLinkPrefix + name] = link.url
        }
        // Each site's OWN name for the release, out of its "### <site>" block
        // under "## Sources". That block is the only place a per-site title
        // survives the merge — the sections above it keep exactly one title
        // between them — and the sites genuinely disagree: AdultEmpire calls
        // one disc "1 Deck 2 Chairs #5" where Marketplace calls it
        // "1 Deck 2 Chairs 5 - DVD - Red Light District". Which of those you
        // want as a folder name is a judgement, so the menu offers all of them
        // rather than picking.
        let sourceTitles = SourceSections.parse(text).reduce(into: [String: String]()) {
            guard let title = $1.fields["Title"], !title.isEmpty else { return }
            $0[$1.name] = title
        }
        for (site, siteTitle) in sourceTitles {
            fields[Self.sourceTitlePrefix + site] = siteTitle
        }
        let creditsSiteName = creditsSite
            ?? sourceLinks.first(where: { $0.inCredits })?.site
        if let creditsTitle {
            fields[Self.sourceTitlePrefix + (creditsSiteName ?? "Credits")] = creditsTitle
        }
        // "- Source Title:" in ## Release is the same string one of those
        // blocks already carries, correctly attributed. Only files written
        // before per-source blocks existed need it, and there the site is a
        // guess from whichever link happened to be first — which is how a
        // Marketplace title came to be offered as "Rename to IAFD".
        if let releaseTitle, !sourceTitles.values.contains(releaseTitle) {
            let name = sourceLinks.first(where: { !$0.inCredits })?.site ?? "Source"
            fields[Self.sourceTitlePrefix + name] = releaseTitle
        }

        guard !title.isEmpty else { return nil }
        // A hand-set gender WINS over the file, and has to be applied BEFORE
        // the line below re-learns from it.
        //
        // The scraper writes what the site said, and the site is wrong often
        // enough that correcting it by hand is the repair mechanism. This
        // parse used to push the file's answer straight into the store, so
        // "Set as Male" invalidated the cache, this re-parse read
        // `John Smith|f`, and noteGenders overwrote the correction — the
        // name stayed under Starring and the stored record flipped back to
        // female. The file is not re-written; the override rides on top of it.
        let manual = PerformerStore.shared.manualGenders
        if !manual.isEmpty {
            allPerformers = allPerformers.map {
                Performer(name: $0.name, female: manual[$0.name.lowercased()] ?? $0.female)
            }
        }
        // A gendered line settles these names for the WHOLE library, not just
        // this project.
        PerformerStore.shared.noteGenders(allPerformers.map { ($0.name, $0.female) })

        // No hidden gendered line (older file) → fall back to the visible list.
        // That list has no gender, and marking everyone female put men in every
        // cast list — "Brandon Ivory, Darren Jarrow, Finlay Martin" showing as
        // women is what this looked like. Anyone a gendered file has already
        // settled as male now drops out; the rest still show, because the rule
        // is "hide who we KNOW is male", not "hide who we can't confirm".
        if allPerformers.isEmpty, !visibleCast.isEmpty {
            allPerformers = visibleCast.map {
                Performer(name: $0, female: PerformerStore.shared.knownFemale($0) ?? true)
            }
        }
        // Now the genders are known, drop the men from each scene's cast.
        //
        // It happens HERE rather than in the loop above because the gendered
        // all-performers line sits at the END of the file — during the parse a
        // scene row is just names, and which of them are women is not yet a
        // question this file can answer.
        //
        // Same rule as the hide-who-we-KNOW-is-male one above: a name nobody
        // has settled stays in. And a scene left with nobody keeps its row as
        // written, because a breakdown row that names only men is still telling
        // you something — losing it entirely would renumber every scene after.
        let males = Set(allPerformers.filter { !$0.female }.map { $0.name.lowercased() })
        if !males.isEmpty {
            for index in scenes.indices {
                guard let cast = scenes[index].performers else { continue }
                let women = cast.filter { !males.contains($0.lowercased()) }
                guard !women.isEmpty else { continue }
                scenes[index].performers = women
                scenes[index].femalePerformer = women[0]
            }
        }
        return MovieMetadata(title: title, year: year, studio: studio, scenes: scenes,
                            allPerformers: allPerformers, sourceURL: sourceURL, fields: fields)
    }

    /// Existing "## Disc" lines, so a partial update keeps the rest.
    private static func discFacts(in text: String) -> [String: String] {
        guard let start = text.range(of: "\n## Disc\n") else { return [:] }
        let after = text[start.upperBound...]
        let section = after.range(of: "\n## ").map { String(after[..<$0.lowerBound]) } ?? String(after)
        var facts: [String: String] = [:]
        for line in section.components(separatedBy: "\n") where line.hasPrefix("- ") {
            let body = line.dropFirst(2)
            guard let colon = body.firstIndex(of: ":") else { continue }
            let key = String(body[..<colon])
            var value = String(body[body.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            // "interlaced (measured)" reads back as "interlaced".
            if key == "Cadence" { value = value.replacingOccurrences(of: " (measured)", with: "") }
            facts[key] = value
        }
        return facts
    }

    /// What a downstream encoder should do with this cadence. One line, so a
    /// downstream tooling can switch on it without knowing this app's vocabulary.
    static func transcodeAdvice(for cadence: String) -> String {
        switch cadence {
        case "interlaced": "bob-deinterlace to 59.94 fps"
        case "telecine": "inverse-telecine to 23.976 fps"
        default: "no deinterlace, 29.97 fps"
        }
    }

    /// Release/Classification labels worth surfacing, in display order.
    /// "Marketplace Title" isn't displayed as a fact — it's what the store
    /// calls the release, offered as a rename target next to the DVD title.
    static let releaseFields = ["Format", "Released", "SKU", "UPC", "Director", "Category",
                                "Marketplace Title"]

    // MARK: - Preferred performers

    /// Lowercased names from <repo>/preferred-performers.txt (CR- or LF-
    /// separated, one per line). Preferred names lead cast lists,
    /// alphabetical among themselves. Missing file → empty set → no-op.
    /// Preferred names now live in the PerformerStore database (App Support);
    /// the repo txt seeds/merges into it and is rewritten on changes.
    static var preferredPerformers: Set<String> {
        PerformerStore.shared.preferredLowercased
    }

    /// Where the favourites list is WRITTEN: with the LIBRARY.
    ///
    /// A curated list of real people's names, and for a long time the only
    /// copy of it lived on one Mac — so a reinstall lost work nothing could
    /// regenerate, and the export that would have saved it was opt-in. It is
    /// not project data either (a favourite is not a fact about one DVD), so
    /// it sits at the library root as `_DVD Stash/favorite-performers.md`,
    /// where it can be opened and edited in any text editor.
    ///
    /// Markdown, one `- Name` per line, alphabetical.
    static var favoritePerformersFileURL: URL {
        LibraryStore.favouritesFile ?? legacyFavoritesFileURL
    }

    static var legacyFavoritesFileURL: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("DVDtoMP4", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("preferred-performers.txt")
    }

    /// Kept: the vendored Python writer takes this path in its environment.
    static var preferredPerformersFileURL: URL { favoritePerformersFileURL }

    /// Where it is READ from: the library first, then the old local file, then
    /// a checkout beside the app — so an existing list seeds the new home
    /// rather than being lost to the move.
    static func preferredPerformersTxtURL() -> URL? {
        var candidates = [favoritePerformersFileURL, legacyFavoritesFileURL]
        candidates += AppSettings.shared.toolRoots.map {
            $0.appendingPathComponent("preferred-performers.txt")
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// One name per line, whether the file is a plain list or Markdown
    /// bullets. `- Nadia Frost` and `Nadia Frost` are the same name; a heading is
    /// not a name.
    /// One name per line, whether the file is Markdown bullets or the plain
    /// list it used to be.
    ///
    /// If ANY line is a bullet, only bullets are names. That one rule is what
    /// keeps the file's own explanatory header — "Edit freely — one name per
    /// line" — from being read back as a performer called "Edit freely", which
    /// is exactly what the self-test caught. A file with no bullets is the
    /// legacy plain list, where every line is a name.
    static func parseFavorites(_ text: String) -> [String] {
        let lines = text.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("<!--") }
        // Everything from the first bullet onward is the list. Prose can only
        // be the header, so a name typed in by hand WITHOUT a bullet still
        // counts — dropping it was the first thing the self-test caught after
        // "Edit freely" being read as a performer.
        let start = lines.firstIndex { $0.hasPrefix("- ") || $0.hasPrefix("* ") } ?? 0
        return lines[start...].map { line in
            line.hasPrefix("- ") || line.hasPrefix("* ")
                ? String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                : line
        }.filter { !$0.isEmpty }
    }

    /// Write the list back, alphabetical, as Markdown.
    static func writeFavorites(_ names: [String]) {
        let unique = Array(Set(names.map { $0.trimmingCharacters(in: .whitespaces) }))
            .filter { !$0.isEmpty }
            .sorted { $0.lowercased() < $1.lowercased() }
        let body = "# Favorite Performers\n\n"
            + "Edit freely — one name per line. The app reads this on launch.\n\n"
            + unique.map { "- \($0)" }.joined(separator: "\n") + "\n"
        try? body.write(to: favoritePerformersFileURL, atomically: true, encoding: .utf8)
    }

    /// Raw names from the txt, original casing, for the database merge.
    static func preferredPerformersFromTxt() -> [String] {
        guard let file = preferredPerformersTxtURL(),
              let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return parseFavorites(text)
    }

    /// Preferred names first (alphabetical among themselves), rest in source order.
    static func preferOrder(_ names: [String]) -> [String] {
        let favorites = names
            .filter { preferredPerformers.contains($0.lowercased()) }
            .sorted { $0.lowercased() < $1.lowercased() }
        return favorites + names.filter { !preferredPerformers.contains($0.lowercased()) }
    }

    // MARK: - History

    /// Snapshot the project's CURRENT metadata.md into local Application
    /// Support before anything touches it. The NAS keeps only the single live
    /// file; history lives at
    /// ~/Library/Application Support/DVDtoMP4/metadata-history/<project>/.
    static func snapshotHistory(projectFolder: URL) {
        let live = ProjectLayout.metadataMarkdown(of: projectFolder)
        guard let data = try? Data(contentsOf: live) else { return }
        // With the project. This was the ONLY copy of a film's previous
        // metadata and it lived on one Mac — so the history of the thing was
        // separable from the thing, and a reinstall silently ended it. A .md
        // is a couple of KB; keeping every revision beside the film costs
        // nothing and is the whole point of having them.
        let dir = ProjectLayout.historyFolder(of: projectFolder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        try? data.write(to: dir.appendingPathComponent("\(formatter.string(from: Date())).md"))
    }

    // MARK: - Write

    /// Persist an in-app IAFD lookup into the project folder so it survives the
    /// session. Creates metadata.md in the scraper's format, or appends an IAFD
    /// block to an existing file that lacks one.
    /// Write the disc's headline facts into metadata.md as a "## Disc"
    /// section — the one line worth keeping out of the old disc-info.md
    /// (title count, fps, interlaced/progressive), without the per-title
    /// dump nobody read. Machine-written, so unlike the IAFD section this
    /// one is replaced in place on every rescan. Creates metadata.md only
    /// if it already exists — a scan should not invent a metadata file.
    ///
    /// Every field is optional and merges with what's already there: the disc
    /// scan knows the summary, the cadence probe knows the cadence, and
    /// neither should wipe the other's line.
    @discardableResult
    static func saveDiscSummary(_ summary: String? = nil, mainTitleVideo: String? = nil,
                                cadence: String? = nil, cadenceDetail: String? = nil,
                                projectFolder: URL) -> Bool {
        let file = ProjectLayout.metadataMarkdown(of: projectFolder)
        guard var text = try? String(contentsOf: file, encoding: .utf8) else { return false }

        let existing = discFacts(in: text)
        let summary = summary ?? existing["Summary"]
        let mainTitleVideo = mainTitleVideo ?? existing["Main title"]
        let cadence = cadence ?? existing["Cadence"]
        let cadenceDetail = cadenceDetail ?? existing["Cadence detail"]

        var body = "## Disc\n"
        if let summary, !summary.isEmpty { body += "- Summary: \(summary)\n" }
        if let mainTitleVideo, !mainTitleVideo.isEmpty {
            body += "- Main title: \(mainTitleVideo)\n"
        }
        // The measured verdict, and what a transcoder should DO about it. The
        // header flag above is what the disc claims; this is what the pixels
        // say, and they disagree often enough that a downstream encoder
        // branching on the header alone gets it wrong.
        if let cadence, !cadence.isEmpty {
            body += "- Cadence: \(cadence) (measured)\n"
            body += "- Transcode: \(transcodeAdvice(for: cadence))\n"
            if let cadenceDetail, !cadenceDetail.isEmpty {
                body += "- Cadence detail: \(cadenceDetail)\n"
            }
        }

        if let start = text.range(of: "\n## Disc\n") {
            // Replace the existing section, up to the next heading or EOF.
            let after = text[start.upperBound...]
            let end = after.range(of: "\n## ").map { text.index(start.upperBound, offsetBy: text.distance(from: start.upperBound, to: $0.lowerBound)) }
                ?? text.endIndex
            // Identical section → don't touch the NAS. This is called on every
            // project view, and a write per view over SMB is pure cost.
            // Keep body's trailing newline so the blank line before the next
            // heading survives.
            //
            // TRUE, not false: the answer callers want is "does metadata.md
            // carry these facts now", and it does. Returning false here meant
            // "already correct" was indistinguishable from "couldn't read the
            // file" — which printed a warning accusing a perfectly good
            // metadata.md of being unreadable, and released the cadence
            // probe's in-flight guard, so an up-to-date project re-probed the
            // NAS on every single view.
            guard String(text[start.lowerBound..<end]) != "\n" + body else { return true }
            text.replaceSubrange(start.lowerBound..<end, with: "\n" + body)
        } else {
            if !text.hasSuffix("\n") { text += "\n" }
            text += "\n" + body
        }
        ProjectLayout.ensureFolders(of: projectFolder)
        try? text.write(to: file, atomically: true, encoding: .utf8)
        invalidate(projectFolder)
        return true
    }

    /// Replace the credits section's scene list with what a person decided.
    ///
    /// `saveCredits` deliberately refuses to overwrite a section that already has
    /// scenes — a re-import must not quietly discard a landed lookup. This is
    /// the opposite case and needs its own door: somebody looked at the
    /// breakdown, saw a scene the source got wrong, and said so. History is
    /// snapshotted first, as it is for every write here.
    ///
    /// Only the `- Scenes:` rows are touched. Everything else in the section —
    /// the source URL, the year, the hidden all-performers line the ripper's
    /// dropdowns read — is somebody else's fact and stays exactly as written.
    ///
    /// `credits` is ordered, and its INDEX is the scene number. That is what
    /// makes deletion do the obvious thing: drop scene 3 and the old scene 4
    /// becomes scene 3, with no renumbering step to forget.
    @discardableResult
    static func saveBreakdown(_ credits: [String], projectFolder: URL) throws -> URL {
        let file = ProjectLayout.metadataMarkdown(of: projectFolder)
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              creditsSectionRange(in: text) != nil else {
            throw MetadataError.noCreditsSection(file)
        }
        snapshotHistory(projectFolder: projectFolder)
        try rewriteBreakdown(in: text, credits: credits)
            .write(to: file, atomically: true, encoding: .utf8)
        AppleDouble.strip(file)
        invalidate(projectFolder)
        return file
    }

    /// The edit itself, as a pure function on the text — so the rule it
    /// encodes can be checked without a project on disk.
    static func rewriteBreakdown(in original: String, credits: [String]) -> String {
        var text = original
        guard let section = creditsSectionRange(in: text) else { return text }
        let sectionEnd = text.range(of: "\n## ", range: section.upperBound..<text.endIndex)?
            .lowerBound ?? text.endIndex
        var lines = String(text[section.lowerBound..<sectionEnd]).components(separatedBy: "\n")

        // Drop the old list: the "- Scenes:" line and the indented rows under
        // it. Anything not indented ends the list, which is the same rule the
        // parser reads it back with.
        var rebuilt: [String] = []
        var index = 0
        var insertAt: Int?
        while index < lines.count {
            if lines[index].trimmingCharacters(in: .whitespaces) == "- Scenes:" {
                insertAt = rebuilt.count
                index += 1
                while index < lines.count, lines[index].hasPrefix("  ") { index += 1 }
                continue
            }
            rebuilt.append(lines[index])
            index += 1
        }

        let rows = credits.enumerated().map { "  - Scene \($0.offset + 1): \($0.element)" }
        if !rows.isEmpty {
            // Back where the old list was, so the section keeps its shape. A
            // section that never had one gets it after the last "- " line,
            // before any trailing comment or blank.
            let at = insertAt ?? ((rebuilt.lastIndex { $0.hasPrefix("- ") }).map { $0 + 1 }
                                  ?? rebuilt.count)
            rebuilt.insert(contentsOf: ["- Scenes:"] + rows, at: min(at, rebuilt.count))
        }
        lines = rebuilt

        text.replaceSubrange(section.lowerBound..<sectionEnd, with: lines.joined(separator: "\n"))
        return text
    }

    static func saveCredits(_ meta: MovieMetadata, sourceURL: String?, projectFolder: URL) throws -> URL {
        snapshotHistory(projectFolder: projectFolder)
        let file = ProjectLayout.metadataMarkdown(of: projectFolder)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())

        var performers: [String] = []
        for scene in meta.scenes where !scene.femalePerformer.isEmpty {
            if !performers.contains(scene.femalePerformer) { performers.append(scene.femalePerformer) }
        }
        performers = preferOrder(performers)

        var iafd = [Self.creditsSection]
        // Which site this came from, as DATA rather than as the section name.
        // Naming the section after the scraper would mean every new site
        // invents a new heading that both this parser and the Python writer
        // have to learn; a value keeps one heading forever and lets two
        // sources coexist without colliding.
        let sourceSite = (sourceURL?.isEmpty == false ? sourceURL : meta.sourceURL)
            .flatMap { URL(string: $0) }
            .flatMap { ScraperEngine.shared.definition(for: $0)?.name }
        if let sourceSite {
            iafd.append("- Source Site: \(sourceSite)")
        }
        // What the source calls this movie. The "# Title" heading is derived
        // from the folder name and an existing metadata.md is never rewritten,
        // so without this line nothing on disk records the canonical title —
        // and "Dunes" being "Dunes 1" is exactly what a rename would fix.
        if !meta.title.isEmpty {
            iafd.append("- Title: \(meta.title)")
        }
        if meta.year > 0 {
            iafd.append("- Year: \(meta.year)")
        }
        if !performers.isEmpty {
            iafd.append("- Performers: \(performers.joined(separator: "; "))")
        }
        if !meta.scenes.isEmpty {
            iafd.append("- Scenes:")
            for scene in meta.scenes {
                iafd.append("  - Scene \(scene.number): \(scene.femalePerformer)")
            }
        }
        let source = (sourceURL?.isEmpty == false) ? sourceURL : meta.sourceURL
        if let source, !source.isEmpty {
            iafd.append("- Source: \(source)")
        }
        if !meta.allPerformers.isEmpty {
            // Full gendered cast, hidden from rendered markdown — the Scene
            // Ripper's performer dropdowns read it back.
            let encoded = meta.allPerformers
                .map { "\($0.name)|\($0.female ? "f" : "m")" }
                .joined(separator: "; ")
            iafd.append("<!-- all-performers: \(encoded) -->")
        }
        iafd.append("- Retrieved: \(today) (in-app lookup\(sourceSite.map { ", \($0)" } ?? ""))")

        if FileManager.default.fileExists(atPath: file.path) {
            var existing = try String(contentsOf: file, encoding: .utf8)
            if let sectionStart = Self.creditsSectionRange(in: existing) {
                let sectionEnd = existing.range(of: "\n## ", range: sectionStart.upperBound..<existing.endIndex)?.lowerBound
                    ?? existing.endIndex
                let section = existing[sectionStart.lowerBound..<sectionEnd]
                // A section WITH scenes is real data — never overwritten. A
                // scene-less one is a failed import (transient bad fetch,
                // unparsed page variant): replace it instead of dead-ending
                // every retry forever. History was snapshotted above.
                guard !section.contains("- Scenes:") else { throw MetadataError.alreadyHasCredits(file) }
                existing.removeSubrange(sectionStart.lowerBound..<sectionEnd)
                while existing.hasSuffix("\n\n") { existing.removeLast() }
            }
            let joined = existing.hasSuffix("\n") ? existing : existing + "\n"
            ProjectLayout.ensureFolders(of: projectFolder)
            try (joined + "\n" + iafd.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
            invalidate(projectFolder)
            return file
        }

        var lines = ["# \(meta.title)", "", "## Release", "- Title: \(meta.title)"]
        if meta.year > 0 { lines.append("- Year: \(meta.year)") }
        if let studio = meta.studio, !studio.isEmpty { lines.append("- Studio: \(studio)") }
        if !performers.isEmpty {
            lines += ["", "## Cast"] + performers.map { "- \($0)" }
        }
        lines += [""] + iafd
        lines += ["", "## Provenance",
                  "- IAFD: year, performers, and scene data",
                  "- Retrieved: \(today)",
                  "- Match confidence: review the source page before treating as canonical"]
        ProjectLayout.ensureFolders(of: projectFolder)
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        invalidate(projectFolder)
        return file
    }

    #if DEBUG
    /// Every project already on disk uses the OLD headings. The parser was made
    /// source-neutral after 300+ files were written, so this pins the exact
    /// legacy shape: "## IAFD" credits, "- Marketplace Title:", and two
    /// "- Source:" URLs that must be attributed to sites by host, not by name.
    static let legacyFormatSelfTest: Void = {
        let sample = """
        # Some Title

        ## Release
        - Marketplace Title: Some Title - DVD - A Studio
        - Studio: A Studio

        ## Cast
        - Jane Doe

        ## Provenance
        - Source: https://www.adultdvdmarketplace.com/dvd_view_1.html

        ## IAFD
        - Title: Some Title 1
        - Year: 2006
        - Scenes:
          - Scene 1: Jane Doe
        - Source: https://www.iafd.com/title.rme/id=abc
        """
        guard let meta = parse(text: sample) else {
            assertionFailure("legacy metadata.md no longer parses")
            return
        }
        assert(meta.title == "Some Title", "heading title: \(meta.title)")
        assert(meta.year == 2006, "year: \(meta.year)")
        assert(meta.scenes.count == 1, "scenes: \(meta.scenes.count)")
        // Links and titles must be attributed per site, keyed by prefix. The
        // names come from the installed scrapers; when none are installed the
        // entries still appear under their fallback keys rather than vanishing.
        let links = meta.fields.filter { $0.key.hasPrefix(sourceLinkPrefix) }
        assert(links.count == 2, "expected 2 source links, got \(links.count): \(links)")
        assert(links.values.contains { $0.contains("iafd.com") })
        assert(links.values.contains { $0.contains("adultdvdmarketplace.com") })
        let titles = meta.fields.filter { $0.key.hasPrefix(sourceTitlePrefix) }
        assert(titles.values.contains("Some Title 1"), "credits title lost: \(titles)")
        assert(titles.values.contains { $0.hasPrefix("Some Title - DVD") },
               "release title lost: \(titles)")
        // The current heading must parse identically.
        let modern = sample.replacingOccurrences(of: "## IAFD", with: creditsSection)
        assert(parse(text: modern)?.scenes.count == 1, "current heading does not parse")
        assert(meta.hasUsableBreakdown, "a scene with a credited performer is a breakdown")

        // Measured on Coastline 5: AdultEmpire supplied six scene rows and
        // credited nobody on any of them. Counting rows called that a finished
        // breakdown, so Organize skipped the metadata step outright and IAFD —
        // whose search returns exactly one hit for this title — was never
        // asked. Rows without names are a scene COUNT.
        let countOnly = """
        # Some Title

        ## Sources
        ### AdultEmpire
        - Title: Some Title
        - Scenes:
          - Scene 1 (18 min) [starts<=260s]
          - Scene 2 (20 min) [starts<=1410s]
        - Source: https://www.adultdvdempire.com/1/x.html
        """
        guard let thin = parse(text: countOnly) else {
            assertionFailure("a source-only metadata.md no longer parses")
            return
        }
        assert(!thin.scenes.isEmpty, "the rows are still real — they carry timings")
        // Titleless rows must still yield their timings. Reading those only
        // inside the title's branch is what made every one of these blank.
        assert(thin.scenes.first?.startsBefore == 260,
               "a scene row with no title still measures where it starts")
        assert(thin.scenes.first?.minutes == 18)
        assert(!thin.hasUsableBreakdown,
               "scene rows that credit nobody must not pass for a breakdown")
        assert(thin.namedScenes.isEmpty)

        // Per-field priority when both sources have the scene. AE owns the
        // timings — its preview stills are the only place they exist — and
        // IAFD owns the cast, which is what a rip gets named from.
        let both = """
        # Some Title

        ## IAFD
        - Scenes:
          - Scene 1: Jane Doe, John Roe

        ## Sources
        ### AdultEmpire
        - Title: Some Title
        - Scenes:
          - Scene 1 — Some Guy (18 min) [starts<=260s]
        - Source: https://www.adultdvdempire.com/1/x.html
        """
        guard let merged = parse(text: both)?.scenes.first else {
            assertionFailure("a two-source metadata.md no longer parses")
            return
        }
        assert(merged.startsBefore == 260, "only AdultEmpire measures where a scene starts")
        assert(merged.femalePerformer == "Jane Doe", "the rip is named from IAFD's cast")
        assert(merged.detail?.contains("John Roe") == true,
               "AdultEmpire enrichment must not cost IAFD's own credit line")
        // `performers` is the scene's CAST, whoever supplied it — it used to be
        // AdultEmpire's field by default rather than by rule, because the IAFD
        // reader kept only the first name and never populated it. Now that IAFD
        // fills it, the rule stated two comments up is the one under test:
        // IAFD owns the cast, AE owns the timings, and AE fills the cast only
        // where IAFD credited nobody.
        assert(merged.performers?.contains("Jane Doe") == true,
               "the cast of a scene IAFD credited is IAFD's")
        assert(merged.performers?.contains("John Roe") == true,
               "every name on the row, not just the lead")
        assert(merged.performers?.contains("Some Guy") != true,
               "AdultEmpire must not displace a cast IAFD already gave")

        // Editing the breakdown by hand. Round-tripped through the parser
        // rather than string-matched, so it pins the behaviour and not the
        // formatting: drop a scene and the ones after it move up.
        let before = """
        # Some Title

        ## Credits
        - Source Site: IAFD
        - Year: 2001
        - Scenes:
          - Scene 1: Ann
          - Scene 2: Bea
          - Scene 3: WRONG
          - Scene 4: Cass
        - Source: https://www.iafd.com/title.rme/id=abc
        <!-- all-performers: Ann|f; Bea|f; Cass|f -->
        """
        let kept = ["Ann", "Bea", "Cass"]
        let edited = rewriteBreakdown(in: before, credits: kept)
        guard let after = parse(text: edited) else {
            assertionFailure("a hand-edited breakdown no longer parses")
            return
        }
        assert(after.scenes.map(\.femalePerformer) == kept,
               "deleting a scene renumbers the rest: \(after.scenes.map(\.femalePerformer))")
        assert(after.scenes.count == 3 && after.scenes.last?.number == 3,
               "the numbers are positions, not labels")
        // Everything else in the section is somebody else's fact.
        assert(after.year == 2001, "the year survived a scene edit")
        assert(after.allPerformers.count == 3, "the hidden cast line survived a scene edit")
        assert(edited.contains("iafd.com/title.rme/id=abc"), "the source URL survived")
    }()

    /// One rename option per site that named the release, and no phantom third.
    ///
    /// Site names here come from the "### <site>" headings in the text, not
    /// from an installed scraper, so this pins a relationship rather than a
    /// string somebody could rename: every source block that carries a Title
    /// gets its own entry, and the merged "- Source Title:" — which is a COPY
    /// of one of them — does not also appear under a guessed name. That guess
    /// is what offered a Marketplace title as "Rename to IAFD".
    static let perSourceTitlesSelfTest: Void = {
        let sample = """
        # Folder Name

        ## Release
        - Title: Folder Name
        - Source Title: Five - DVD - A Studio

        ## Sources
        ### AdultEmpire
        - Title: Five #5
        - Source: https://www.adultempire.com/1167251/x.html
        ### Adult DVD Marketplace
        - Title: Five - DVD - A Studio
        - Source: https://www.adultdvdmarketplace.com/dvd_view_1.html

        ## Disc
        - Summary: 11 titles

        ## Credits
        - Scenes:
          - Scene 1: Lead Actress
        - Source: https://www.iafd.com/title.rme/id=abc
        """
        guard let meta = parse(text: sample) else {
            assertionFailure("per-source metadata.md no longer parses")
            return
        }
        let titles = meta.fields.filter { $0.key.hasPrefix(sourceTitlePrefix) }
        assert(titles[sourceTitlePrefix + "AdultEmpire"] == "Five #5", "\(titles)")
        assert(titles[sourceTitlePrefix + "Adult DVD Marketplace"] == "Five - DVD - A Studio",
               "\(titles)")
        assert(titles.count == 2, "release title duplicated under a guessed site: \(titles)")
        // The breakdown still comes from the credits section, and "## Disc"
        // between Sources and Credits must not swallow either.
        assert(meta.scenes.count == 1, "scenes: \(meta.scenes.count)")
    }()

    /// AdultEmpire data merges with IAFD: AE supplies enrichment fields
    /// (title, minutes, startsBefore, performers), IAFD keeps ownership of
    /// femalePerformer. Extra AE scenes that IAFD lacks are added. Files with
    /// only one source parse unchanged.
    static let adultEmpireScenesSelfTest: Void = {
        // Both IAFD and AE: IAFD scene enriched with AE data.
        let both = """
        # Test Title

        ## Credits
        - Title: Test Title
        - Year: 2020
        - Scenes:
          - Scene 1: Lead Actress
          - Scene 2: Another Actress
        - Source: https://www.iafd.com/title.rme/id=abc

        ## Sources

        ### AdultEmpire
        - Scenes:
          - Scene 1: Scene One — Lead Actress, Supporting Actor (10 min) [starts<=60s]
          - Scene 2: Scene Two — Another Actress, Male Actor (15 min) [starts<=180s]
        """
        guard let meta = parse(text: both) else {
            assertionFailure("IAFD + AE metadata.md no longer parses")
            return
        }
        assert(meta.scenes.count == 2, "expected 2 scenes, got \(meta.scenes.count)")
        assert(meta.scenes[0].femalePerformer == "Lead Actress", "scene 1 lead: \(meta.scenes[0].femalePerformer)")
        assert(meta.scenes[0].title == "Scene One", "scene 1 title: \(meta.scenes[0].title ?? "nil")")
        assert(meta.scenes[0].minutes == 10, "scene 1 minutes: \(meta.scenes[0].minutes ?? -1)")
        assert(meta.scenes[0].startsBefore == 60, "scene 1 startsBefore: \(meta.scenes[0].startsBefore ?? -1)")
        // IAFD credited one person to scene 1 and AdultEmpire credits two, and
        // IAFD wins: the cast is the half a rip is named from, so a source that
        // is only here for timings does not get to add people to it. This
        // asserted 2 back when the IAFD reader kept only a row's first name and
        // never populated `performers` at all — so AE's list landed by default
        // rather than by rule, men included.
        assert(meta.scenes[0].performers == ["Lead Actress"],
               "IAFD owns the cast: \(meta.scenes[0].performers ?? [])")

        // The other half of that rule, which nothing pinned: AE is the
        // fallback, so a scene IAFD lists but credits NOBODY on takes AE's
        // cast. "IAFD wins" must not turn into "an empty IAFD row wins".
        let creditsBlank = """
        # Test Title

        ## Credits
        - Source Site: IAFD
        - Scenes:
          - Scene 1:

        ## Sources

        ### AdultEmpire
        - Scenes:
          - Scene 1: Scene One — Lead Actress, Supporting Actor (10 min) [starts<=60s]
        """
        if let blank = parse(text: creditsBlank)?.scenes.first {
            assert(blank.performers?.contains("Lead Actress") == true,
                   "AdultEmpire fills a scene IAFD credited nobody on: \(blank.performers ?? [])")
        } else {
            assertionFailure("an uncredited IAFD row with AE beside it no longer parses")
        }

        // Only IAFD: no enrichment, backward compat.
        let onlyCredits = """
        # Test Title
        ## Credits
        - Title: Test Title
        - Year: 2020
        - Scenes:
          - Scene 1: Lead Actress
        - Source: https://www.iafd.com/title.rme/id=abc
        """
        guard let metaCredits = parse(text: onlyCredits) else {
            assertionFailure("IAFD-only metadata.md no longer parses")
            return
        }
        assert(metaCredits.scenes.count == 1, "IAFD only: expected 1 scene, got \(metaCredits.scenes.count)")
        assert(metaCredits.scenes[0].title == nil, "IAFD only: scene should have no title")

        // Only AE (measured: Night Shift 34 case): becomes the breakdown.
        let onlyAE = """
        # Test Title

        ## Sources

        ### AdultEmpire
        - Scenes:
          - Scene 1: First Scene — Performer One (8 min) [starts<=45s]
          - Scene 2: Second Scene — Performer Two (12 min) [starts<=150s]
        """
        guard let metaAE = parse(text: onlyAE) else {
            assertionFailure("AE-only metadata.md no longer parses")
            return
        }
        assert(metaAE.scenes.count == 2, "AE only: expected 2 scenes, got \(metaAE.scenes.count)")
        assert(metaAE.scenes[0].femalePerformer == "Performer One", "AE only: scene 1 lead: \(metaAE.scenes[0].femalePerformer)")
        assert(metaAE.scenes[0].title == "First Scene", "AE only: scene 1 title: \(metaAE.scenes[0].title ?? "nil")")

        // AE has more scenes than IAFD (measured: Night Shift 34, 5 vs 4): keep both.
        let aeMore = """
        # Test Title

        ## Credits
        - Title: Test Title
        - Year: 2020
        - Scenes:
          - Scene 1: Actress One
          - Scene 2: Actress Two
          - Scene 3: Actress Three
          - Scene 4: Actress Four
        - Source: https://www.iafd.com/title.rme/id=abc

        ## Sources

        ### AdultEmpire
        - Scenes:
          - Scene 1: First — Actress One (10 min) [starts<=60s]
          - Scene 2: Second — Actress Two (12 min) [starts<=150s]
          - Scene 3: Third — Actress Three (11 min) [starts<=200s]
          - Scene 4: Fourth — Actress Four (13 min) [starts<=260s]
          - Scene 5: Fifth — Actress Five (9 min) [starts<=310s]
        """
        guard let metaAEMore = parse(text: aeMore) else {
            assertionFailure("AE > IAFD metadata.md no longer parses")
            return
        }
        assert(metaAEMore.scenes.count == 5, "AE > IAFD: expected 5 scenes, got \(metaAEMore.scenes.count)")
        assert(metaAEMore.scenes[3].femalePerformer == "Actress Four", "scene 4 lead: \(metaAEMore.scenes[3].femalePerformer)")
        assert(metaAEMore.scenes[4].femalePerformer == "Actress Five", "scene 5 lead from AE: \(metaAEMore.scenes[4].femalePerformer)")
        assert(metaAEMore.scenes[4].title == "Fifth", "scene 5 title from AE: \(metaAEMore.scenes[4].title ?? "nil")")
    }()
    #endif

}
