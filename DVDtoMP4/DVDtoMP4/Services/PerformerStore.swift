import Foundation

// The app's performer database: preferred flag + IAFD headshot per name.
// Lives in Application Support/DVDtoMP4/performers (performers.json plus one
// jpg per performer, shared across every project). The repo's
// preferred-performers.txt stays the simple editing surface: its names merge
// in as preferred on every launch (additive), and the txt is rewritten when
// the database changes so the zsh/python metadata writers keep seeing the
// same list. ponytail: removing a name means editing the txt AND the json —
// a Settings manager can come later if that ever hurts.

struct PerformerRecord: Codable {
    var name: String
    var preferred: Bool
    var headshot: String?   // filename inside the performers directory
    /// nil = never seen gendered. Learned from any project whose metadata.md
    /// carries the hidden all-performers line, and then known library-wide.
    var female: Bool?
    /// Did a PERSON set that, rather than a scraped file?
    ///
    /// Without this the store cannot tell the two apart, and the scraped
    /// answer wins by simply being written last — which is what happened:
    /// setting a gender by hand invalidated the metadata cache, the re-parse
    /// read `Aaron Hollis|f` out of the file, and `noteGenders` wrote it
    /// straight back over the correction. The setting was destroyed by the
    /// re-read it had just triggered, so the name never moved and trying
    /// again did the same thing.
    ///
    /// Optional, not `Bool = false`: a synthesised Codable init THROWS on a
    /// missing key rather than using the default, and every record already on
    /// disk is missing this one.
    var genderManual: Bool?
    /// Stash performer metadata: id, canonical name, aliases, link.
    var stash: StashRecord?
    /// Their IAFD page, learned from any movie page that credits them.
    ///
    /// Library-wide once seen anywhere, the same as `female`: a name settled
    /// by one disc is settled for every disc, and a person's page does not
    /// depend on which film you came from.
    var iafd: String?
}

struct StashRecord: Codable {
    let id: String
    let name: String        // canonical name from Stash
    let aliases: [String]   // all aliases
    let gender: String?
    let birthdate: String?
    let country: String?
    let ethnicity: String?
    let sceneCount: Int?
    let favorite: Bool?
    let rating: Int?

    /// Link back to Stash for the user's reference: `<base>/performers/<id>`
    func link(base: URL) -> URL {
        base.appendingPathComponent("performers/\(id)")
    }
}

final class PerformerStore: @unchecked Sendable {
    static let shared = PerformerStore()

    private let queue = DispatchQueue(label: "performer-store")
    private var records: [PerformerRecord] = []

    /// Faces live with the library, not with this Mac.
    ///
    /// 341 downloaded headshots sat in Application Support. Somebody who has
    /// been through thousands of discs should not re-fetch every face because
    /// they changed machines — and each one is a Cloudflare-gated request, so
    /// "it can just download again" was never as cheap as it sounded.
    ///
    /// Falls back to the old local folder when no library root is configured,
    /// which is first launch and nothing else.
    static var directory: URL {
        LibraryStore.performers ?? legacyDirectory
    }

    static var legacyDirectory: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DVDtoMP4/performers", isDirectory: true)
    }

    private static var indexURL: URL { directory.appendingPathComponent("performers.json") }

    private init() {
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        Self.adoptLegacyStore()
        reload()
    }

    /// Re-read the index from whatever `directory` resolves to NOW.
    private func reload() {
        if let data = try? Data(contentsOf: Self.indexURL),
           let decoded = try? JSONDecoder().decode([PerformerRecord].self, from: data) {
            records = decoded
        }
        // Merge the txt every launch: dropping a name into the file still
        // works exactly like before the database existed.
        var changed = false
        for name in ProjectMetadataService.preferredPerformersFromTxt() {
            if let index = records.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                if !records[index].preferred {
                    records[index].preferred = true
                    changed = true
                }
            } else {
                records.append(PerformerRecord(name: name, preferred: true, headshot: nil, female: nil))
                changed = true
            }
        }
        if changed { persistLocked() }
    }

    /// Run the adoption again now that a library root is definitely known.
    ///
    /// The singleton can be built before one is — the PIN gate means nothing
    /// constructs the UI until somebody unlocks, and whoever touches this
    /// first decides when `directory` gets resolved. Doing the migration only
    /// in `init` meant that if it ever ran too early it skipped in silence and
    /// never came back. This is called from `loadLibrary`, which by definition
    /// happens after the roots are real, and is a no-op once there is nothing
    /// left to bring across.
    func migrateIfNeeded() {
        Self.adoptLegacyStore()
        queue.sync {
            presentFiles = nil   // pictures may have landed since the listing
            reload()             // and the index may have gained every gender
        }
    }

    /// Bring the old local database and its faces across, once.
    ///
    /// Moving this data to the library moved the DESTINATION and left the data
    /// behind: 341 downloaded faces and a 56 KB performers.json carrying every
    /// gender, Stash link and headshot filename stayed in Application Support,
    /// and the first launch afterwards read an empty folder. Nothing was lost
    /// — but every face was queued to be re-fetched through Cloudflare, which
    /// is the exact cost this move existed to avoid.
    ///
    /// Merged, not replaced: whatever has been learned since the move is on
    /// the library and must win, while everything only the old file knows is
    /// filled in behind it. Pictures copy rather than move, because a NAS that
    /// drops mid-copy must not take the only copy with it — the old folder is
    /// small and can be deleted by hand.
    private static func adoptLegacyStore() {
        let fm = FileManager.default
        let legacy = legacyDirectory
        guard directory.standardizedFileURL != legacy.standardizedFileURL,
              let old = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles]),
              !old.isEmpty
        else { return }

        for file in old where file.pathExtension.lowercased() == "jpg" {
            let target = directory.appendingPathComponent(file.lastPathComponent)
            guard !fm.fileExists(atPath: target.path) else { continue }
            try? fm.copyItem(at: file, to: target)
        }

        // The index. Anything already on the library wins; the old file only
        // fills gaps, per field — a record that has been re-learned with a
        // gender but no headshot should end up with both.
        guard let oldData = try? Data(contentsOf: legacy.appendingPathComponent("performers.json")),
              let oldRecords = try? JSONDecoder().decode([PerformerRecord].self, from: oldData),
              !oldRecords.isEmpty
        else { return }
        var merged: [String: PerformerRecord] = [:]
        for record in oldRecords { merged[record.name.lowercased()] = record }
        let currentData = try? Data(contentsOf: indexURL)
        let current = currentData.flatMap {
            try? JSONDecoder().decode([PerformerRecord].self, from: $0)
        } ?? []
        for record in current {
            let key = record.name.lowercased()
            guard var base = merged[key] else { merged[key] = record; continue }
            base.name = record.name
            base.preferred = base.preferred || record.preferred
            if let v = record.headshot { base.headshot = v }
            if let v = record.female { base.female = v }
            if let v = record.stash { base.stash = v }
            if let v = record.iafd { base.iafd = v }
            merged[key] = base
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(merged.values.sorted { $0.name < $1.name }) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    var all: [PerformerRecord] {
        queue.sync { records }
    }

    /// Favourite names as written, in ONE lock — what `FavoriteScenes.credits`
    /// matches filenames against. `preferredLowercased` is a Set for membership
    /// tests; this is the ordered list for substring matching.
    var preferredNames: [String] {
        queue.sync { records.filter(\.preferred).map(\.name) }
    }

    var preferredLowercased: Set<String> {
        queue.sync { Set(records.filter(\.preferred).map { $0.name.lowercased() }) }
    }

    /// Filenames present in the headshot folder, listed once.
    ///
    /// This is asked once per cast member per render, and the faces now live on
    /// the library — so the `fileExists` that used to be a local stat became an
    /// SMB round trip inside a view body. One listing answers every name.
    /// Invalidated by `noteHeadshot`, which is the only thing that adds one.
    private var presentFiles: Set<String>?

    /// Must be called on `queue`.
    private func headshotFilesLocked() -> Set<String> {
        if let presentFiles { return presentFiles }
        let listed = Set((try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path)) ?? [])
        presentFiles = listed
        return listed
    }

    func headshotURL(for name: String) -> URL? {
        queue.sync {
            guard let record = records.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
                  let file = record.headshot,
                  headshotFilesLocked().contains(file) else { return nil }
            return Self.directory.appendingPathComponent(file)
        }
    }

    /// Store a downloaded headshot; creates a (non-preferred) record for a
    /// new name so the picture is kept even before anyone stars them.
    func noteHeadshot(name: String, data: Data) {
        queue.sync {
            let slug = name.lowercased()
                .map { $0.isLetter || $0.isNumber ? $0 : "-" }
                .reduce(into: "") { if !($0.hasSuffix("-") && $1 == "-") { $0.append($1) } }
            let file = "\(slug).jpg"
            // A downloaded headshot is served at whatever the site chose. Most
            // are already small enough that this returns nil and the bytes go
            // in untouched — the never-grow rule decides, not this call site.
            let stored = ImageOptimizer.optimized(data) ?? data
            try? stored.write(to: Self.directory.appendingPathComponent(file), options: .atomic)
            presentFiles?.insert(file)
            if let index = records.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                records[index].headshot = file
            } else {
                records.append(PerformerRecord(name: name, preferred: false, headshot: file, female: nil))
            }
            persistLocked()
        }
    }

    /// Download castbox headshots we don't already have. IAFD's no-photo
    /// placeholder is skipped. Returns how many pictures landed.
    func fetchHeadshots(for performers: [Performer]) async -> Int {
        var fetched = 0
        for performer in performers {
            guard let src = performer.headshot, !src.lowercased().contains("nophoto"),
                  headshotURL(for: performer.name) == nil,
                  let url = URL(string: src) else { continue }
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            request.setValue("https://www.iafd.com/", forHTTPHeaderField: "Referer")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  data.count > 1000 else { continue }
            noteHeadshot(name: performer.name, data: data)
            fetched += 1
        }
        return fetched
    }

    /// Must be called on `queue`. Writes the json and mirrors the preferred
    /// list to Application Support — always, rather than only when a checkout
    /// copy happened to exist, so the list survives without the repo.
    private func persistLocked() {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: Self.indexURL, options: .atomic)
        }
        try? preferredListText().write(to: ProjectMetadataService.preferredPerformersFileURL,
                                       atomically: true, encoding: .utf8)
    }

    /// The preferred names, one per line — the format both this app and the
    /// Python writer read, and what Export hands the user.
    private func preferredListText() -> String {
        let names = records.filter(\.preferred).map(\.name)
            .sorted { $0.lowercased() < $1.lowercased() }
        // Markdown, because this file now sits beside the library where a
        // person can open it. Both readers strip the bullet, so an edited
        // plain list still works.
        return "# Favorite Performers\n\n"
            + "Edit freely — one name per line. The app reads this on launch.\n\n"
            + names.map { "- \($0)" }.joined(separator: "\n") + "\n"
    }

    // MARK: - Gender, learned across the whole library

    /// Remember a gender read from a project's hidden all-performers line.
    ///
    /// Only 10 of 34 metadata.md files carry that line today, so most projects
    /// fall back to the visible "## Cast" list where gender is absent. Pooling
    /// what the gendered files DO say means a name settled in one project is
    /// known everywhere — Darren Jarrow is marked male in one file, so he stops
    /// appearing in every other project's cast list too.
    /// Batched on purpose: a cast line carries 25+ names, and persisting per
    /// name meant one JSON write AND one txt rewrite each. Parsing runs on the
    /// main thread on a cache miss, so that was 50 file writes in the middle of
    /// a render. One pass, one write, and nothing at all when nothing changed.
    func noteGenders(_ pairs: [(name: String, female: Bool)]) {
        guard !pairs.isEmpty else { return }
        queue.sync {
            if Self.mergeGenders(&records, pairs: pairs) { persistLocked() }
        }
    }

    /// Merge scraped genders in, leaving hand-set ones alone. Returns whether
    /// anything actually changed.
    ///
    /// Pure and static so the precedence rule can have a self-test at all:
    /// `persistLocked` rewrites favourite-performers.md ON THE LIBRARY, so a
    /// test that went through the instance method would replace a real file
    /// full of real names with two fixtures.
    static func mergeGenders(_ records: inout [PerformerRecord],
                             pairs: [(name: String, female: Bool)]) -> Bool {
        var changed = false
        for (name, female) in pairs {
            if let i = records.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
                // A person outranks a file. Skipping here is the whole fix:
                // this runs on every metadata parse, so without it a scraped
                // value overwrites a hand-set one within milliseconds of it
                // being made.
                if records[i].genderManual == true { continue }
                if records[i].female != female { records[i].female = female; changed = true }
            } else {
                records.append(PerformerRecord(name: name, preferred: false,
                                               headshot: nil, female: female))
                changed = true
            }
        }
        return changed
    }

    /// Read every project's hidden gendered line before anything renders.
    ///
    /// Without this the result depends on parse ORDER: a project read before
    /// the file that settles a name gets the old answer and the parse cache
    /// then keeps it. One cheap pass — the hidden line only, no full parse —
    /// pools every gender first, and invalidating afterwards means whatever was
    /// already cached is re-read against the complete picture.
    func primeGenders(projectFolders: [URL]) {
        var pairs: [(name: String, female: Bool)] = []
        for folder in projectFolders {
            let file = folder.appendingPathComponent("metadata.md")
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  let line = text.components(separatedBy: "\n")
                      .first(where: { $0.contains("<!-- all-performers: ") }) else { continue }
            let body = line
                .replacingOccurrences(of: "<!-- all-performers: ", with: "")
                .replacingOccurrences(of: " -->", with: "")
            for entry in body.components(separatedBy: "; ") {
                let parts = entry.components(separatedBy: "|")
                guard let name = parts.first?.trimmingCharacters(in: .whitespaces),
                      !name.isEmpty, parts.count > 1 else { continue }
                pairs.append((name, parts[1].trimmingCharacters(in: .whitespaces) != "m"))
            }
        }
        noteGenders(pairs)
        for folder in projectFolders { ProjectMetadataService.invalidate(folder) }
    }

    /// Set (or clear) a gender by hand. Wins over anything scraped, because a
    /// person looking at the name is better evidence than a page that omitted
    /// the marker — and it is the only way to settle a name no file genders.
    func setGender(_ name: String, female: Bool?) {
        queue.sync {
            // Clearing hands the name back to the scrapers; setting pins it.
            let manual = female != nil
            if let i = records.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
                records[i].female = female
                records[i].genderManual = manual
            } else {
                records.append(PerformerRecord(name: name, preferred: false,
                                               headshot: nil, female: female,
                                               genderManual: manual))
            }
            persistLocked()
        }
    }

    /// Every hand-set gender: lowercased name → female, in ONE lock.
    ///
    /// A snapshot rather than a `knownFemale` per name, because the caller is
    /// a cast split running inside a view body over a couple of dozen names —
    /// two dozen lock acquisitions per render is exactly the shape CLAUDE.md
    /// warns about, and this is read the same way `preferredLowercased` is.
    var manualGenders: [String: Bool] {
        queue.sync {
            var out: [String: Bool] = [:]
            for record in records where record.genderManual == true {
                if let female = record.female { out[record.name.lowercased()] = female }
            }
            return out
        }
    }

    /// Star (or unstar) somebody from wherever their name appears.
    ///
    /// Writes straight through to `favorite-performers.md` on the library, so
    /// the file a person edits by hand and the heart they click in the cast
    /// list are the same list — there is no import step between them.
    func setFavorite(_ name: String, _ favorite: Bool) {
        queue.sync {
            if let i = records.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
                guard records[i].preferred != favorite else { return }
                records[i].preferred = favorite
            } else {
                guard favorite else { return }
                records.append(PerformerRecord(name: name, preferred: true,
                                               headshot: nil, female: nil))
            }
            persistLocked()
        }
    }

    func isFavorite(_ name: String) -> Bool {
        queue.sync {
            records.first { $0.name.lowercased() == name.lowercased() }?.preferred ?? false
        }
    }

    /// Remember the IAFD links a movie page carried. Batched for the same
    /// reason `noteGenders` is: a cast line is 25 names and this runs during a
    /// metadata parse, so per-name persistence meant 25 writes mid-render.
    func noteIAFDLinks(_ pairs: [(name: String, url: String)]) {
        guard !pairs.isEmpty else { return }
        queue.sync {
            var changed = false
            for (name, url) in pairs where !url.isEmpty {
                if let i = records.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
                    if records[i].iafd != url { records[i].iafd = url; changed = true }
                } else {
                    records.append(PerformerRecord(name: name, preferred: false,
                                                   headshot: nil, female: nil, iafd: url))
                    changed = true
                }
            }
            if changed { persistLocked() }
        }
    }

    /// Their IAFD page if any disc has ever credited them with one.
    func iafdLink(_ name: String) -> URL? {
        queue.sync {
            records.first { $0.name.lowercased() == name.lowercased() }?.iafd
        }.flatMap(URL.init(string:))
    }

    /// nil when this name has never been seen with a gender attached.
    func knownFemale(_ name: String) -> Bool? {
        queue.sync {
            records.first { $0.name.lowercased() == name.lowercased() }?.female
        }
    }

    // MARK: - Import / export

    /// Merge a list of names in as preferred. Additive: importing never demotes
    /// anyone, so combining two machines' lists is safe in either direction.
    /// Returns how many names were newly promoted.
    @discardableResult
    func importPreferred(from url: URL) throws -> Int {
        let text = try String(contentsOf: url, encoding: .utf8)
        let names = text.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return queue.sync {
            var added = 0
            for name in names {
                if let index = records.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
                    if !records[index].preferred { records[index].preferred = true; added += 1 }
                } else {
                    records.append(PerformerRecord(name: name, preferred: true, headshot: nil, female: nil))
                    added += 1
                }
            }
            persistLocked()
            return added
        }
    }

    /// Write the preferred list wherever the user picked.
    func exportPreferred(to url: URL) throws {
        try queue.sync { preferredListText() }
            .write(to: url, atomically: true, encoding: .utf8)
    }

    /// How many names are currently preferred — for the Settings summary.
    var preferredCount: Int {
        queue.sync { records.filter(\.preferred).count }
    }

    // MARK: - Stash Integration

    /// Build an alias index: library name (lowercased, trimmed) → Stash record.
    /// Includes both the canonical name and all aliases from each performer.
    private func buildAliasIndex() -> [String: StashRecord] {
        var index: [String: StashRecord] = [:]
        for record in records {
            guard let stash = record.stash else { continue }
            let key = stash.name.lowercased().trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { index[key] = stash }
            for alias in stash.aliases {
                let aliasKey = alias.lowercased().trimmingCharacters(in: .whitespaces)
                if !aliasKey.isEmpty { index[aliasKey] = stash }
            }
        }
        return index
    }

    /// Look up a performer by name in the alias index. Case and whitespace insensitive.
    func lookupStash(name: String) -> StashRecord? {
        queue.sync {
            let key = name.lowercased().trimmingCharacters(in: .whitespaces)
            let index = buildAliasIndex()
            return index[key]
        }
    }

    /// Sync performers from Stash. Merges Stash data into existing records:
    /// - Fills nil `female` from Stash's gender, but never overwrites a hand-set one
    /// - Adds or updates `stash` field with Stash metadata
    /// - Downloads headshots for performers we don't already have
    /// Returns the number of library names that resolved through aliases.
    func syncFromStash(client: StashClient, baseURL: URL) async throws -> Int {
        let performers = try await client.allPerformers()

        var resolved = 0
        var headshots: [(name: String, url: URL)] = []

        // ponytail: merge happens synchronously on the queue, headshots download after
        queue.sync {
            var changed = false

            for stashPerformer in performers {
                let stashRecord = StashRecord(
                    id: stashPerformer.id,
                    name: stashPerformer.name,
                    aliases: stashPerformer.alias_list ?? [],
                    gender: stashPerformer.gender,
                    birthdate: stashPerformer.birthdate,
                    country: stashPerformer.country,
                    ethnicity: stashPerformer.ethnicity,
                    sceneCount: stashPerformer.scene_count,
                    favorite: stashPerformer.favorite,
                    rating: stashPerformer.rating100
                )

                // Try exact name match first
                if let index = records.firstIndex(where: { $0.name.lowercased() == stashPerformer.name.lowercased() }) {
                    if records[index].stash == nil {
                        records[index].stash = stashRecord
                        changed = true
                    }
                    // Fill gender if nil and Stash has it
                    if records[index].female == nil, let gender = stashPerformer.gender {
                        let isFemale = !gender.lowercased().hasPrefix("m")
                        records[index].female = isFemale
                        changed = true
                    }
                    resolved += 1
                } else {
                    // Try alias match
                    if let aliases = stashPerformer.alias_list {
                        for alias in aliases {
                            if let index = records.firstIndex(where: { $0.name.lowercased() == alias.lowercased() }) {
                                if records[index].stash == nil {
                                    records[index].stash = stashRecord
                                    changed = true
                                }
                                if records[index].female == nil, let gender = stashPerformer.gender {
                                    let isFemale = !gender.lowercased().hasPrefix("m")
                                    records[index].female = isFemale
                                    changed = true
                                }
                                resolved += 1
                                break
                            }
                        }
                    }
                }

                // Queue headshot download if available and not already downloaded
                if let imagePath = stashPerformer.image_path,
                   let headshotURL = URL(string: imagePath, relativeTo: baseURL) {
                    let slug = stashPerformer.name.lowercased()
                        .map { $0.isLetter || $0.isNumber ? $0 : "-" }
                        .reduce(into: "") { if !($0.hasSuffix("-") && $1 == "-") { $0.append($1) } }
                    let file = "\(slug).jpg"
                    let path = Self.directory.appendingPathComponent(file).path
                    if !FileManager.default.fileExists(atPath: path) {
                        headshots.append((stashPerformer.name, headshotURL))
                    }
                }
            }

            if changed { persistLocked() }
        }

        // Download headshots outside the queue to avoid blocking
        for (name, url) in headshots {
            do {
                let data = try await client.downloadHeadshot(from: url)
                noteHeadshot(name: name, data: data)
            } catch {
                // Silent failure — missing a headshot doesn't fail the sync
                continue
            }
        }

        return resolved
    }

    // MARK: - Self-test

    #if DEBUG
    static func selfTest() {
        // Test alias index: Marlee→Audrey case (the real case from the user's
        // library). Performer exists with canonical name "Marley Danes" and
        // aliases including "Marlee Danes". Library name is "Marlee Danes".
        let audrey = StashRecord(
            id: "1",
            name: "Marley Danes",
            aliases: ["Marlee Danes", "Marly Dane", "Marla Dane"],
            gender: "f",
            birthdate: nil,
            country: nil,
            ethnicity: nil,
            sceneCount: 42,
            favorite: nil,
            rating: nil
        )
        let store = PerformerStore()
        store.queue.sync {
            store.records = [
                PerformerRecord(name: "Marlee Danes", preferred: false, headshot: nil, female: nil, stash: audrey),
                PerformerRecord(name: "Jenna Jameson", preferred: true, headshot: nil, female: true, stash: nil),
            ]
        }

        // Test alias lookup — exact name
        assert(store.lookupStash(name: "Marley Danes")?.id == "1", "Exact name lookup failed")

        // Test alias lookup — library alias
        assert(store.lookupStash(name: "Marlee Danes")?.id == "1", "Alias lookup (library name) failed")

        // Test alias lookup — alternate alias
        assert(store.lookupStash(name: "Marly Dane")?.id == "1", "Alias lookup (alternate) failed")

        // Test case insensitivity
        assert(store.lookupStash(name: "MARLEE DANES")?.id == "1", "Case insensitivity failed")

        // Test whitespace trimming
        assert(store.lookupStash(name: "  Marlee Danes  ")?.id == "1", "Whitespace trimming failed")

        // Test no match
        assert(store.lookupStash(name: "Nonexistent Performer") == nil, "Nonexistent lookup should return nil")

        // Test performer with no Stash
        assert(store.lookupStash(name: "Jenna Jameson") == nil, "Non-Stash performer should not resolve")

        // Gender precedence. Aaron Hollis is credited `|f` in Teenage
        // Spermaholics 5's hidden all-performers line; marking him male was
        // undone by the very re-parse that marking him triggered, so he never
        // moved to Also Starring and the stored record flipped back to female.
        // The relationship, not the wording: a hand-set gender survives a file
        // that disagrees, and ONLY for the name somebody actually set.
        var genders = [
            PerformerRecord(name: "Aaron Hollis", preferred: false, headshot: nil,
                            female: false, genderManual: true),
            PerformerRecord(name: "Lena Vale", preferred: false, headshot: nil,
                            female: true, genderManual: nil),
        ]
        let changed = mergeGenders(&genders, pairs: [("Aaron Hollis", true), ("Lena Vale", false)])
        assert(genders[0].female == false,
               "a hand-set gender must survive a file that says otherwise")
        assert(genders[1].female == false,
               "a name nobody set still follows the file — the skip is selective, not a no-op")
        assert(changed, "and a real change still reports itself so it gets persisted")

        // An unknown name is still learned, manual flag absent.
        var fresh: [PerformerRecord] = []
        _ = mergeGenders(&fresh, pairs: [("Jon Dorsey", false)])
        assert(fresh.count == 1 && fresh[0].female == false && fresh[0].genderManual != true,
               "a newly learned gender is not a manual override")

        // The snapshot the cast split reads: hand-set names only, lowercased.
        let genderStore = PerformerStore()
        genderStore.queue.sync { genderStore.records = genders }
        let manual = genderStore.manualGenders
        assert(manual["aaron hollis"] == false, "the snapshot carries hand-set genders, lowercased")
        assert(manual["lena vale"] == nil, "and carries ONLY those, or it would pin every scraped name")
    }
    #endif
}
