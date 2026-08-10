import Foundation

// Native metadata import: the engine parses a scraped page, this writes what
// the vendored python writer used to — the per-source record under
// Metadata/, the "## Sources" block and credits section in metadata.md, and
// the covers. One parser and one writer, both driven by the same definition
// data, so the two can no longer disagree about what a page said.
//
// The merge rule the python spelled as a hardcoded site list is DATA here:
// definitions carry `priority`, release facts fall through the sources in
// that order, and the year leads with the credits-capable source — it parses
// the year out of its title heading where the others infer one from a full
// release date.

enum MetadataImportError: LocalizedError {
    case noDefinition(String)
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .noDefinition(let host):
            "No installed metadata plugin claims \(host)."
        case .parseFailed(let site):
            "The \(site) plugin matched this page but could not read a title from it."
        }
    }
}

enum MetadataImport {
    struct Options {
        var downloadArtwork = true
        var replaceArtwork = false
        var stageArtwork = false
        var sourceURL: String?
    }

    /// Import one scraped page into a project. Returns log lines.
    static func run(html: String, url: URL, projectFolder: URL,
                    options: Options) async throws -> [String] {
        try await runBatch(pages: [(html, url)], projectFolder: projectFolder, options: options)
    }

    /// Import several pages at once (a project's saved source pages). Every
    /// page is PARSED before anything is written, so a fresh metadata.md
    /// renders from all the records rather than whichever page happened to
    /// go first.
    static func runBatch(pages: [(html: String, url: URL)], projectFolder: URL,
                         options: Options) async throws -> [String] {
        var parsed: [(definition: ScraperDefinition, meta: MovieMetadata,
                      html: String, url: URL)] = []
        for (html, url) in pages {
            guard let definition = ScraperEngine.shared.definition(for: url) else {
                if pages.count == 1 {
                    throw MetadataImportError.noDefinition(url.host ?? url.absoluteString)
                }
                continue
            }
            guard let meta = try? ScraperEngine.shared.parseMovie(html: html, url: url),
                  !meta.title.isEmpty else {
                if pages.count == 1 { throw MetadataImportError.parseFailed(definition.name) }
                continue
            }
            parsed.append((definition, meta, html, url))
        }
        guard !parsed.isEmpty else {
            throw MetadataImportError.parseFailed("installed plugins")
        }
        // Facts leaders first, credits last — the order the release fields
        // and the artwork want.
        parsed.sort { ($0.definition.priority ?? .max, $0.definition.name)
                    < ($1.definition.priority ?? .max, $1.definition.name) }

        var messages: [String] = []
        ProjectMetadataService.snapshotHistory(projectFolder: projectFolder)

        // What EACH site said, kept whole and overwritten on re-scrape —
        // sources disagree in ways worth seeing, and the disagreement is the
        // evidence that two spellings are aliases.
        let metadataDir = projectFolder.appendingPathComponent(ProjectLayout.folderName,
                                                               isDirectory: true)
        try FileManager.default.createDirectory(at: metadataDir, withIntermediateDirectories: true)
        var records: [(ScraperDefinition, SourceRecord)] = []
        for (definition, meta, _, url) in parsed {
            let record = sourceRecord(from: meta, definition: definition,
                                      sourceURL: options.sourceURL ?? url.absoluteString)
            let sectionText = renderSourceSection(record).joined(separator: "\n") + "\n"
            try sectionText.write(to: metadataDir.appendingPathComponent(
                "scraper-\(definition.effectiveSlug).md"), atomically: true, encoding: .utf8)
            records.append((definition, record))
            messages.append("\(definition.name): \(record.fields.count) field(s), "
                            + "\(record.cast.count) cast, \(record.scenes.count) scene(s)")
        }

        // metadata.md: an existing file is never rewritten — its Sources
        // block is upserted (replace-not-append) and a credits section is
        // appended only if it lacks one. A fresh file is rendered whole from
        // every per-source record on disk.
        let file = ProjectLayout.metadataMarkdown(of: projectFolder)
        if let existing = try? String(contentsOf: file, encoding: .utf8) {
            var updated = existing
            for (_, record) in records {
                updated = upsertSourceSection(in: updated, name: record.name,
                                              block: renderSourceSection(record))
            }
            if updated != existing {
                try updated.write(to: file, atomically: true, encoding: .utf8)
                messages.append("Sources: updated "
                                + records.map(\.1.name).joined(separator: ", "))
            }
        } else {
            let title = projectFolder.lastPathComponent
                .trimmingCharacters(in: CharacterSet(charactersIn: "!~ "))
            let text = renderFreshMetadata(title: title,
                                           records: storedRecords(metadataDir: metadataDir),
                                           order: definitionOrder(),
                                           creditsName: ScraperEngine.shared.creditsDefinition?.name)
            let target = ProjectLayout.metadataMarkdownForWriting(of: projectFolder)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try text.write(to: target, atomically: true, encoding: .utf8)
            messages.append("Metadata created: \(target.lastPathComponent)")
        }

        // The credits section (scene breakdown) comes from the scenes-capable
        // page; appended only when the file lacks one.
        if let credits = parsed.first(where: { $0.definition.movie?.scenes != nil
                                               && !$0.meta.scenes.isEmpty }) {
            let current = (try? String(contentsOf: ProjectLayout.metadataMarkdown(of: projectFolder),
                                       encoding: .utf8)) ?? ""
            if ProjectMetadataService.creditsSectionRange(in: current) == nil {
                _ = try? ProjectMetadataService.saveCredits(credits.meta,
                                                         sourceURL: options.sourceURL ?? credits.url.absoluteString,
                                                         projectFolder: projectFolder)
                messages.append("Credits: imported \(credits.meta.scenes.count) scene(s)")
            } else {
                messages.append("Credits: metadata.md already has a breakdown")
            }
        }

        if options.downloadArtwork {
            // First page whose definition finds covers wins — they're sorted
            // so the richest source of box art leads.
            for (_, _, html, url) in parsed {
                let artwork = await downloadArtwork(html: html, url: url,
                                                    projectFolder: projectFolder, options: options)
                messages += artwork
                if artwork.contains(where: { $0.hasPrefix("Artwork:") && !$0.contains("failed")
                                             && !$0.contains("no covers") })
                    || artwork.contains(where: { $0.hasPrefix("Artwork staged") }) { break }
            }
        }
        return messages
    }

    // MARK: - Saved pages (no URL survives a save)

    /// The page URL and definition for HTML that may have arrived as a file:
    /// a declared URL wins; otherwise the definition is sniffed from the
    /// markup and the URL recovered from the page's own canonical link.
    static func resolve(html: String, declaredURL: String?) -> (URL, ScraperDefinition)? {
        if let declared = declaredURL.flatMap(URL.init(string:)),
           let definition = ScraperEngine.shared.definition(for: declared) {
            return (declared, definition)
        }
        guard let definition = ScraperEngine.shared.definition(forSavedPage: html) else { return nil }
        if let canonical = canonicalURL(in: html),
           ScraperEngine.shared.definition(for: canonical)?.name == definition.name {
            return (canonical, definition)
        }
        guard let fallback = URL(string: "https://www.\(definition.hosts.first ?? "")/") else {
            return nil
        }
        return (fallback, definition)
    }

    /// `<link rel="canonical">` or og:url, either attribute order.
    static func canonicalURL(in html: String) -> URL? {
        for pattern in [#"<link[^>]+rel=["']canonical["'][^>]+href=["']([^"']+)["']"#,
                        #"<link[^>]+href=["']([^"']+)["'][^>]+rel=["']canonical["']"#,
                        #"property=["']og:url["'][^>]+content=["']([^"']+)["']"#,
                        #"content=["']([^"']+)["'][^>]+property=["']og:url["']"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern,
                                                       options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..., in: html)
            if let match = regex.firstMatch(in: html, range: range),
               match.numberOfRanges > 1,
               let captured = Range(match.range(at: 1), in: html),
               let url = URL(string: String(html[captured])), url.host != nil {
                return url
            }
        }
        return nil
    }

    // MARK: - Per-source record

    static func sourceRecord(from meta: MovieMetadata, definition: ScraperDefinition,
                             sourceURL: String?) -> SourceRecord {
        var record = SourceRecord(name: definition.name)
        record.fields = meta.fields
        if !meta.title.isEmpty { record.fields["Title"] = meta.title }
        if meta.year > 0 { record.fields["Year"] = String(meta.year) }
        if let studio = meta.studio, !studio.isEmpty { record.fields["Studio"] = studio }
        if let sourceURL, !sourceURL.isEmpty { record.fields["Source"] = sourceURL }
        record.cast = ProjectMetadataService.preferOrder(meta.allPerformers.map(\.name))
        record.scenes = meta.scenes.map { scene in
            var out = SourceRecord.Scene(number: scene.number)
            out.title = scene.title ?? ""
            out.performers = scene.performers?.joined(separator: ", ")
                ?? scene.detail ?? scene.femalePerformer
            out.minutes = scene.minutes ?? 0
            out.startsBefore = scene.startsBefore
            return out
        }
        return record
    }

    /// One source's own answers as markdown lines, in the shape
    /// SourceSections reads back — that parser is the contract now.
    static func renderSourceSection(_ record: SourceRecord) -> [String] {
        var lines = ["### \(record.name)"]
        // Stable field order: identity first, provenance last.
        let ordered = ["Title", "Year", "Released", "Production Year", "Runtime",
                       "Studio", "Distributor", "Director", "SKU", "UPC",
                       "Discs", "Rating", "Categories", "Features", "Description"]
        for label in ordered {
            if let value = record.fields[label], !value.isEmpty {
                lines.append("- \(label): \(value)")
            }
        }
        // Anything the definition collected beyond the known labels still
        // lands — a new site's extra fact must not need a code change here.
        for label in record.fields.keys.sorted()
        where !ordered.contains(label) && label != "Source" {
            if let value = record.fields[label], !value.isEmpty {
                lines.append("- \(label): \(value)")
            }
        }
        if !record.cast.isEmpty {
            lines.append("- Cast: " + record.cast.joined(separator: "; "))
        }
        if !record.scenes.isEmpty {
            lines.append("- Scenes:")
            for scene in record.scenes {
                var bits = "  - Scene \(scene.number)"
                if !scene.title.isEmpty { bits += ": \(scene.title)" }
                if !scene.performers.isEmpty { bits += " — \(scene.performers)" }
                if scene.minutes > 0 { bits += " (\(scene.minutes) min)" }
                if let starts = scene.startsBefore { bits += " [starts<=\(starts)s]" }
                lines.append(bits)
            }
        }
        if let source = record.fields["Source"], !source.isEmpty {
            lines.append("- Source: \(source)")
        }
        return lines.count > 1 ? lines : []
    }

    /// Add or replace one source's section under "## Sources". Replace, not
    /// append: re-importing a page should update what that source says, not
    /// stack a second copy. Every other source's section stays byte-for-byte.
    static func upsertSourceSection(in text: String, name: String, block: [String]) -> String {
        guard !block.isEmpty else { return text }
        let body = text.hasSuffix("\n") ? text : text + "\n"
        let rendered = block.joined(separator: "\n") + "\n"
        guard let heading = body.range(of: "\n## Sources\n") else {
            return body + "\n## Sources\n" + rendered
        }
        let tail = String(body[heading.upperBound...])
        let (section, remainder) = tail.range(of: "\n## ").map {
            (String(tail[..<$0.lowerBound]) + "\n", String(tail[$0.lowerBound...]))
        } ?? (tail, "")
        // Split at line-leading "### ": part 0 is any preamble, every other
        // part is one source's block. Drop only this source's old block; the
        // rest keep their bytes.
        var parts: [String] = [""]
        for line in section.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("### ") { parts.append(String(line) + "\n") }
            else { parts[parts.count - 1] += String(line) + "\n" }
        }
        let kept = parts.filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.hasPrefix("### \(name)\n")
        }
        var rebuilt = kept.joined()
        while rebuilt.hasSuffix("\n\n") { rebuilt.removeLast() }
        return String(body[..<heading.lowerBound]) + "\n## Sources\n" + rebuilt + rendered + remainder
    }

    // MARK: - Fresh metadata.md

    /// Every per-source record already on disk, name → record.
    static func storedRecords(metadataDir: URL) -> [SourceRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: metadataDir,
                                                                  includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("scraper-")
                              && $0.pathExtension == "md" }
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .flatMap { SourceSections.parse("\n## Sources\n" + $0) }
    }

    static func definitionOrder() -> [String: Int] {
        Dictionary(uniqueKeysWithValues: ScraperEngine.shared.definitions()
            .map { ($0.name, $0.priority ?? .max) })
    }

    /// The merged best answer, rendered once for a project with no
    /// metadata.md yet. Release facts fall through the sources in definition
    /// priority order; the year leads with the credits source.
    static func renderFreshMetadata(title: String, records: [SourceRecord],
                                    order: [String: Int], creditsName: String?) -> String {
        let ranked = records.sorted {
            (order[$0.name] ?? .max, $0.name) < (order[$1.name] ?? .max, $1.name)
        }
        let yearRanked = ranked.sorted {
            ($0.name == creditsName ? 0 : 1) < ($1.name == creditsName ? 0 : 1)
        }
        func pick(_ label: String, from list: [SourceRecord]) -> String? {
            list.compactMap { $0.fields[label] }.first { !$0.isEmpty }
        }
        var lines = ["# \(title)", "", "## Release", "- Title: \(title)"]
        if let source = pick("Title", from: ranked), source != title {
            lines.append("- Source Title: \(source)")
        }
        if let year = pick("Year", from: yearRanked) { lines.append("- Year: \(year)") }
        for label in ["Format", "Studio", "Distributor", "Released", "Runtime",
                      "SKU", "Discs", "UPC", "Director"] {
            if let value = pick(label, from: ranked) { lines.append("- \(label): \(value)") }
        }
        var classification: [String] = []
        if let categories = pick("Categories", from: ranked) {
            classification.append("- Category: \(categories)")
        }
        if !classification.isEmpty {
            lines += ["", "## Classification"] + classification
        }
        if let cast = ranked.first(where: { !$0.cast.isEmpty })?.cast {
            lines += ["", "## Cast"] + ProjectMetadataService.preferOrder(cast).map { "- \($0)" }
        }
        lines += ["", "## Sources"]
        for record in ranked {
            lines += renderSourceSection(record)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Artwork

    private static func downloadArtwork(html: String, url: URL, projectFolder: URL,
                                        options: Options) async -> [String] {
        let urls = ScraperEngine.shared.artworkURLs(html: html, url: url)
        guard urls.front != nil || urls.back != nil else {
            return ["Artwork: the plugin found no covers on this page"]
        }
        var messages: [String] = []
        for (stem, remote) in [("cover-front", urls.front), ("cover-back", urls.back)] {
            guard let remote else { continue }
            do {
                var request = URLRequest(url: remote)
                request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                                 forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, data.count > 2048 else {
                    messages.append("Artwork: \(stem) fetch failed or was a placeholder")
                    continue
                }
                let ext = remote.pathExtension.isEmpty ? "jpg" : remote.pathExtension.lowercased()
                let existing = (try? FileManager.default.contentsOfDirectory(
                    at: projectFolder, includingPropertiesForKeys: nil))?
                    .first { $0.lastPathComponent.hasPrefix(stem + ".") }
                if let existing, !options.replaceArtwork {
                    guard options.stageArtwork else {
                        messages.append("Artwork: kept existing \(existing.lastPathComponent)")
                        continue
                    }
                    // Staged beside the one the user liked: they say yes or
                    // no with both on screen, nothing is clobbered.
                    let staged = projectFolder.appendingPathComponent("\(stem).incoming.\(ext)")
                    try data.write(to: staged)
                    messages.append("Artwork staged: \(staged.lastPathComponent)")
                    continue
                }
                if let existing { try? FileManager.default.removeItem(at: existing) }
                let target = projectFolder.appendingPathComponent("\(stem).\(ext)")
                try data.write(to: target)
                messages.append("Artwork: \(target.lastPathComponent) downloaded")
                // Optimize AT THE WRITER, so every path that lands a cover gets
                // it — the hands-free organize import used to skip this because
                // only the interactive path called finishMetadataImport, and a
                // 30 MB poster then crossed SMB on every render. Trim the
                // scanner-bed white first, then shrink; both are no-ops when
                // there's nothing to gain (ImageOptimizer never grows a file).
                messages += finalizeCover(at: target)
            } catch {
                messages.append("Artwork: \(stem) failed — \(error.localizedDescription)")
            }
        }
        return messages
    }

    /// Trim + optimize one just-written cover. Both helpers are no-ops when
    /// there's nothing to gain, so this is safe to call on every cover the
    /// import writes.
    private static func finalizeCover(at url: URL) -> [String] {
        var messages: [String] = []
        if let trim = CoverArt.trimWhiteBorder(at: url) {
            messages.append("Cover: trimmed white border on \(url.lastPathComponent) — \(trim)")
        }
        if let saving = ImageOptimizer.optimize(at: url) {
            messages.append("Cover: optimized \(url.lastPathComponent) — \(saving.text)")
        }
        return messages
    }
}

#if DEBUG
extension MetadataImport {
    static func selfTest() {
        // Round trip: what this writer renders, SourceSections must read
        // back identically — that parser is the contract, not any site.
        var record = SourceRecord(name: "TestSite")
        record.fields = ["Title": "Sample Movie 9", "Year": "2001", "SKU": "12345",
                         "Source": "https://example.test/title/1"]
        record.cast = ["Jane Doe", "John Smith"]
        record.scenes = [
            {
                var s = SourceRecord.Scene(number: 1)
                s.title = "Opening"; s.performers = "Jane Doe, John Smith"
                s.minutes = 17; s.startsBefore = 180
                return s
            }(),
            SourceRecord.Scene(number: 2),
        ]
        let block = renderSourceSection(record)
        let parsed = SourceSections.parse("\n## Sources\n" + block.joined(separator: "\n") + "\n")
        assert(parsed.count == 1, "\(parsed.count) records")
        let back = parsed[0]
        assert(back.name == "TestSite")
        assert(back.fields["Title"] == "Sample Movie 9" && back.fields["SKU"] == "12345")
        assert(back.fields["Source"] == "https://example.test/title/1",
               "provenance must survive the round trip")
        assert(back.cast == ["Jane Doe", "John Smith"], "\(back.cast)")
        assert(back.scenes.count == 2)
        assert(back.scenes[0].title == "Opening" && back.scenes[0].minutes == 17
               && back.scenes[0].startsBefore == 180, "scene detail lost")

        // Upsert: replace, not append. Another source's section and the rest
        // of the file stay byte-for-byte.
        let original = """
        # Sample Movie 9

        ## Release
        - Title: Sample Movie 9

        ## Sources
        ### OtherSite
        - Title: Sample Movie Nine
        ### TestSite
        - Title: Old Reading

        ## Notes
        - untouched
        """
        var updated = upsertSourceSection(in: original, name: "TestSite", block: block)
        assert(updated.contains("- Title: Sample Movie Nine"), "the other source must survive")
        assert(!updated.contains("Old Reading"), "replace, not append")
        assert(updated.contains("- SKU: 12345"), "the new reading must land")
        assert(updated.contains("## Notes\n- untouched"), "sections after Sources stay")
        assert(updated.components(separatedBy: "### TestSite").count == 2,
               "exactly one section per source")
        // Upserting again changes nothing — re-import must be idempotent.
        let again = upsertSourceSection(in: updated, name: "TestSite", block: block)
        assert(again == updated, "a second identical upsert must be a no-op")
        // A file with no Sources block grows one.
        updated = upsertSourceSection(in: "# T\n", name: "TestSite", block: block)
        assert(SourceSections.parse(updated).count == 1)

        // Fresh render: release facts fall through priority order, the year
        // leads with the credits source, and the whole thing parses back.
        var facts = SourceRecord(name: "FactsSite")
        facts.fields = ["Studio": "Example Studio", "Year": "2003", "SKU": "777"]
        facts.cast = ["Jane Doe"]
        var credits = SourceRecord(name: "CreditsSite")
        credits.fields = ["Year": "2001"]
        let fresh = renderFreshMetadata(title: "Sample Movie 9",
                                        records: [credits, facts],
                                        order: ["FactsSite": 10, "CreditsSite": 30],
                                        creditsName: "CreditsSite")
        assert(fresh.contains("- Year: 2001"),
               "the credits source's year wins over a higher-priority facts source")
        assert(fresh.contains("- Studio: Example Studio") && fresh.contains("- SKU: 777"))
        assert(fresh.contains("## Cast\n- Jane Doe"))
        assert(SourceSections.parse(fresh).count == 2, "both sources render inline")
        assert(fresh.hasPrefix("# Sample Movie 9\n"), "the folder names the file")

        // A saved page's own canonical link recovers the URL a file save
        // threw away — both attribute orders, and og:url as the fallback.
        assert(canonicalURL(in: #"<link rel="canonical" href="https://a.test/movie/1">"#)?
            .absoluteString == "https://a.test/movie/1")
        assert(canonicalURL(in: #"<link href="https://a.test/movie/2" rel="canonical">"#)?
            .absoluteString == "https://a.test/movie/2")
        assert(canonicalURL(in: #"<meta property="og:url" content="https://a.test/movie/3">"#)?
            .absoluteString == "https://a.test/movie/3")
        assert(canonicalURL(in: "<p>no links here</p>") == nil)
    }
}
#endif
