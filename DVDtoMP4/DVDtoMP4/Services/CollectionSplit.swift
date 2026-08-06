import Foundation

// Turning one folder of many movies into a collection of many projects.
//
//   River Road 1-7/                    →   ! River Road/
//     Source/RIVER_ROAD.ISO                  River Road 1/Source/RIVER_ROAD.ISO
//     Source/RIVER_ROAD_2.ISO                River Road 2/Source/RIVER_ROAD_2.ISO
//     …                                       …
//     Metadata/scan-RIVER_ROAD_2.json        River Road 2/Metadata/scan-RIVER_ROAD_2.json
//
// The library already READS this shape — `DVDLibraryScanner.scanLibrary` treats
// a "!"-prefixed folder as a collection parent and makes projects of its
// children. Six such folders were built by hand. This is the missing half: the
// button that makes one.
//
// Everything downstream is per-project — metadata.md, rip-choices.json, the
// scene breakdown, the cover. Seven movies sharing one of each means six of
// them cannot have any, which is why "River Road 1-7" can be organized but
// never actually finished.
//
// The load-bearing distinction is SERIES vs SET. Both look like several discs
// in one folder:
//
//   Harbour 4 d1.iso + Harbour 4 d2.iso    ONE movie, two discs   → together
//   RIVER_ROAD_2.ISO + RIVER_ROAD_3.ISO    TWO movies            → apart
//
// Splitting per-disc instead of per-title would shred every two-disc feature in
// the library. So a filename is read as (series, volume, disc-within-set), and
// discs that agree on volume stay in one project — which is also why
// HARBOUR_LIGHTS_06_DISC_ONE and HARBOUR_LIGHTS_6_DISC_TWO propose nothing at
// all: one volume, one project, already correct.
//
// Like SourceMigration, this runs only when a person presses the button, moves
// rather than copies (same volume — a 7 GB ISO moves instantly), and refuses a
// collision rather than resolving one.
enum CollectionSplit {

    // MARK: - What a filename says

    /// A disc filename split into the three things it can tell us.
    struct DiscName: Equatable {
        /// The series, as written: "RIVER_ROAD", "Harbour".
        let base: String
        /// Which film in the series. Nil when the name carries no number —
        /// the first film in a series is usually just its title.
        let volume: Int?
        /// Which disc of that film, when it says. Nil for single-disc films.
        let disc: Int?
    }

    /// Disc-of-a-set markers, in the spellings the library actually uses:
    /// " d1", "_DISC_ONE", "[Disc1]", "{Disc 2}", "(disc 1)".
    ///
    /// The marker must be introduced by a separator or an opening bracket. Let
    /// it float and "ABCD1" reads as disc 1 of a film called "AB".
    private static let discMarker =
        #"(?:[ _\-]+|[ _\-]*[\(\[\{][ _\-]*)(?:d|disc|dvd|cd)[ _\-]*"#
        + #"(\d+|one|two|three|four|five|six)[ _\-]*[\)\]\}]?$"#
    /// The trailing volume number, with any zero padding: "_06", " 3", "2".
    private static let volumeSuffix = #"[ _\-]*0*(\d+)$"#
    private static let spelled = ["one": 1, "two": 2, "three": 3,
                                  "four": 4, "five": 5, "six": 6]

    /// Read a disc's filename (no extension).
    ///
    /// Order matters: the disc marker comes off FIRST, or "Harbour 4 d1" reads
    /// as volume 1 of a series called "Harbour 4" — every two-disc film in the
    /// library would split into two projects, each holding half a movie.
    static func parse(_ stem: String) -> DiscName {
        var rest = stem
        var disc: Int?
        if let range = rest.range(of: discMarker, options: [.regularExpression, .caseInsensitive]) {
            let marker = String(rest[range]).lowercased()
            let digits = marker.filter(\.isNumber)
            disc = Int(digits) ?? spelled.first { marker.hasSuffix($0.key) }?.value
            if disc != nil { rest = String(rest[rest.startIndex..<range.lowerBound]) }
        }
        var volume: Int?
        if let range = rest.range(of: volumeSuffix, options: .regularExpression) {
            volume = Int(String(rest[range]).filter(\.isNumber))
            if volume != nil { rest = String(rest[rest.startIndex..<range.lowerBound]) }
        }
        let base = rest.trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
        return DiscName(base: base, volume: volume, disc: disc)
    }

    /// Compare series names across the punctuation the library actually uses:
    /// "RIVER_ROAD", "River Road" and "what-an-ass" are one series.
    static func normalize(_ name: String) -> String {
        name.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The series name, taken from the FOLDER rather than the discs, because
    /// the folder is the one place it is spelled the way a person would write
    /// it: "River Road 1-7" gives "River Road", where RIVER_ROAD_2.ISO
    /// would only ever give "RIVER_ROAD 2".
    static func seriesName(fromFolder folder: String) -> String {
        // Trailing range ("1-7", "4 - 9") or a bare trailing number.
        let trimmed = folder.replacingOccurrences(
            of: #"[ _\-]+\d+[ _]*[\-–][ _]*\d+$|[ _\-]+\d+$"#,
            with: "", options: .regularExpression)
        return trimmed.isEmpty ? folder : trimmed
    }

    // MARK: - The plan

    /// One project-to-be: every disc that belongs to the same film.
    struct Member: Identifiable {
        let volume: Int
        /// "River Road 2"
        let name: String
        /// Ordered by disc number, so disc 1 leads.
        let sources: [DVDSource]
        /// Loose files at the parent's root that name this film.
        var artwork: [URL] = []
        var id: Int { volume }
    }

    struct Plan: Identifiable {
        var id: String { destination.path }
        /// The folder as it stands today.
        let parent: URL
        /// "River Road"
        let collectionName: String
        /// Where the parent is about to be renamed to: "! River Road".
        let destination: URL
        let members: [Member]

        var fileCount: Int { members.reduce(0) { $0 + $1.sources.count + $1.artwork.count } }
    }

    /// What splitting this project would produce, or nil if it isn't a series.
    ///
    /// Nil is the common answer and the important one — every ordinary project
    /// and every genuine multi-disc set must pass through untouched.
    static func propose(project: DVDProject) -> Plan? {
        let sources = project.allSources.filter { $0.kind == .iso }
        // A folder whose discs aren't all plain ISOs can't be read this way: a
        // VIDEO_TS tree has no per-film filename to parse, and a folder can
        // only hold one of them anyway.
        guard sources.count >= 2, sources.count == project.allSources.count else { return nil }

        let parsed = sources.map { (source: $0, name: parse($0.url.deletingPathExtension()
                                                           .lastPathComponent)) }
        // Every disc must name the same series. A mixed folder is somebody's
        // filing decision, not a series, and guessing at it moves the wrong
        // films into the wrong projects.
        let series = Set(parsed.map { normalize($0.name.base) })
        guard series.count == 1, let base = series.first, !base.isEmpty else { return nil }

        // An unnumbered disc is the first film — the folder is named "1-7" and
        // nothing else can be 1.
        var byVolume: [Int: [(source: DVDSource, disc: Int?)]] = [:]
        for (source, name) in parsed {
            byVolume[name.volume ?? 1, default: []].append((source, name.disc))
        }
        // Two discs of one film is a SET, and sets are already right. This is
        // the guard that keeps HARBOUR_LIGHTS_06_DISC_ONE / _6_DISC_TWO whole.
        guard byVolume.count >= 2 else { return nil }

        let collectionName = seriesName(fromFolder: project.folderURL.lastPathComponent)
        // Built in named steps: one chained map/sort over a dictionary of
        // tuples is enough to make swiftc give up with "unable to type-check
        // this expression in reasonable time".
        var members: [Member] = []
        for volume in byVolume.keys.sorted() {
            let discs = byVolume[volume] ?? []
            let ordered: [DVDSource] = discs
                .sorted { ($0.disc ?? 0) < ($1.disc ?? 0) }
                .map(\.source)
            members.append(Member(volume: volume,
                                  name: "\(collectionName) \(volume)",
                                  sources: ordered))
        }

        claimArtwork(at: project.folderURL, into: &members)

        let destination = project.folderURL.deletingLastPathComponent()
            .appendingPathComponent("! \(collectionName)", isDirectory: true)
        return Plan(parent: project.folderURL, collectionName: collectionName,
                    destination: destination, members: members)
    }

    /// Hand loose files at the parent's root to the film they name.
    ///
    /// Harbour 4-9 carries ~150 of them — JB4-aposter.jpg, JB7-disc2-VTS-01-0.jpg
    /// — where the film's number leads the filename instead of trailing it, so
    /// `parse` (which reads a disc name) can't answer this question.
    ///
    /// All or nothing: if any file's number names a film that isn't here, or
    /// the letters aren't the same throughout, the reading is wrong and nothing
    /// moves. A folder holding "12 monkeys.jpg" must not file it under film 12.
    private static func claimArtwork(at parent: URL, into members: inout [Member]) {
        let fm = FileManager.default
        let owned = Set(members.flatMap(\.sources).map {
            $0.url.deletingPathExtension().lastPathComponent
        })
        let loose = ((try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil,
                                                  options: [.skipsHiddenFiles])) ?? [])
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true
                    // A file named after a disc already follows that disc.
                    && !owned.contains { url.lastPathComponent.hasPrefix($0) }
            }

        let volumes = Set(members.map(\.volume))
        var prefixes = Set<String>()
        var claims: [Int: [URL]] = [:]
        for url in loose {
            let name = url.lastPathComponent
            guard let match = name.range(of: #"^[A-Za-z]+[ _\-]?\d+"#, options: .regularExpression)
            else { continue }
            let token = String(name[match])
            let letters = token.filter(\.isLetter).uppercased()
            guard let volume = Int(token.filter(\.isNumber)), volumes.contains(volume)
            else { return }   // names a film that isn't here — stop reading it this way
            prefixes.insert(letters)
            claims[volume, default: []].append(url)
        }
        guard prefixes.count == 1 else { return }
        for index in members.indices {
            members[index].artwork = (claims[members[index].volume] ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    // MARK: - Doing it

    struct Result {
        var created: [String] = []
        var problems: [String] = []
        /// Where the collection ended up, so the caller can rescan.
        var collection: URL?
        /// Old → new location of every disc, for anything keyed by path.
        var relocations: [(from: URL, to: URL)] = []
    }

    /// Carry out a plan. Refuses if the collection folder already exists —
    /// merging two collections is a decision, not a migration.
    static func apply(_ plan: Plan) -> Result {
        var result = Result()
        let fm = FileManager.default

        guard !fm.fileExists(atPath: plan.destination.path) else {
            result.problems.append("\(plan.destination.lastPathComponent) already exists — "
                                   + "rename it or move these discs in by hand")
            return result
        }
        // Rename the folder itself rather than building a new one beside it:
        // it is one instant rename on the same volume, and everything the
        // parent already holds (eventlog, .folder_updated.txt, Metadata/) comes
        // along without being touched.
        do {
            try fm.moveItem(at: plan.parent, to: plan.destination)
        } catch {
            result.problems.append("could not rename the folder — \(error.localizedDescription)")
            return result
        }
        result.collection = plan.destination

        func moved(_ url: URL) -> URL {
            // Everything in the plan was addressed before the rename.
            guard url.path.hasPrefix(plan.parent.path) else { return url }
            return plan.destination.appendingPathComponent(
                String(url.path.dropFirst(plan.parent.path.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }

        for member in plan.members {
            let folder = plan.destination.appendingPathComponent(member.name, isDirectory: true)
            var placed = 0
            for source in member.sources {
                let from = moved(source.url)
                // Keep the shape the disc already had: a disc that lived in
                // Source/ stays in Source/, one at the root stays at the root.
                // Organize's own migration handles the rest, and moving 7 GB to
                // change a convention buys nothing.
                let inSource = from.deletingLastPathComponent().lastPathComponent
                    .lowercased() == "source"
                let target = inSource
                    ? folder.appendingPathComponent("Source", isDirectory: true)
                    : folder
                // The .MDS beside an .ISO, and anything else sharing its name.
                let stem = from.deletingPathExtension().lastPathComponent
                let siblings = ((try? fm.contentsOfDirectory(
                    at: from.deletingLastPathComponent(),
                    includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                    .filter { $0.deletingPathExtension().lastPathComponent == stem }
                for file in siblings {
                    guard move(file, into: target, result: &result) else { continue }
                    placed += 1
                    // The disc itself, as opposed to its .MDS — matched by
                    // filename, because these two URLs name the same file by
                    // different routes (one built by string surgery, one handed
                    // back by contentsOfDirectory) and so are never `==`.
                    guard file.lastPathComponent == from.lastPathComponent else { continue }
                    result.relocations.append(
                        (from: source.url,
                         to: target.appendingPathComponent(file.lastPathComponent)))
                }
                // The disc's scan is a permanent fact about that disc; leaving
                // it behind costs a full disc read to relearn.
                let scan = moved(ProjectLayout.scanFile(of: plan.parent, disc: stem))
                if fm.fileExists(atPath: scan.path) {
                    _ = move(scan, into: ProjectLayout.metadataFolder(of: folder), result: &result)
                }
            }
            for image in member.artwork {
                if move(moved(image), into: folder, result: &result) { placed += 1 }
            }
            if placed > 0 { result.created.append("\(member.name) — \(placed) file(s)") }
        }
        AppleDouble.strip(plan.destination)
        // The folders the discs came out of are now empty shells. The scanner
        // no longer reads them as projects either way, but leaving a stray
        // `Source/` in a collection root is a thing to be puzzled over later.
        // Only if genuinely empty — anything still in there is the user's.
        for husk in ["Source", ProjectLayout.folderName] {
            let url = plan.destination.appendingPathComponent(husk, isDirectory: true)
            AppleDouble.strip(url)
            let contents = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles])) ?? []
            if contents.isEmpty { try? fm.removeItem(at: url) }
        }
        return result
    }

    @discardableResult
    private static func move(_ file: URL, into folder: URL, result: inout Result) -> Bool {
        let fm = FileManager.default
        let destination = folder.appendingPathComponent(file.lastPathComponent)
        guard !fm.fileExists(atPath: destination.path) else {
            result.problems.append("\(file.lastPathComponent): "
                                   + "\(folder.lastPathComponent)/ already holds that name")
            return false
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.moveItem(at: file, to: destination)
            // A move on SMB leaves fresh "._" twins at both ends.
            AppleDouble.strip(destination)
            AppleDouble.strip(file)
            return true
        } catch {
            result.problems.append("\(file.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }
}

#if DEBUG
extension CollectionSplit {
    /// Pinned to filenames measured in the library, because the whole feature
    /// rests on telling a series from a set — and getting that backwards moves
    /// half a film into a project of its own.
    static func selfTest() {
        // MARK: what a filename says
        assert(parse("RIVER_ROAD_2") == DiscName(base: "RIVER_ROAD", volume: 2, disc: nil))
        assert(parse("RIVER_ROAD") == DiscName(base: "RIVER_ROAD", volume: nil, disc: nil))
        assert(parse("PAPER_DOLLS2") == DiscName(base: "PAPER_DOLLS", volume: 2, disc: nil))
        // Zero padding is a spelling, not a different film: _06 and _6 are one.
        assert(parse("PAPER_DOLLS_06").volume == parse("PAPER_DOLLS_6").volume)

        // The order the two markers come off in. Read the volume first and
        // "Harbour 4 d1" becomes volume 1 of a series called "Harbour 4".
        let d1 = parse("Harbour 4 d1"), d2 = parse("Harbour 4 d2")
        assert(d1.volume == 4 && d1.disc == 1, "the film is 4; the disc is 1")
        assert(d2.volume == 4 && d2.disc == 2)
        assert(d1.volume == d2.volume, "both discs belong to the same film")
        assert(normalize(d1.base) == normalize(d2.base))

        // Spelled-out disc numbers, and padding that differs between the discs
        // of one set — both true of Harbour Lights 6 on disk.
        let one = parse("HARBOUR_LIGHTS_06_DISC_ONE"), two = parse("HARBOUR_LIGHTS_6_DISC_TWO")
        assert(one.volume == two.volume, "a two-disc set is ONE film")
        assert(one.disc == 1 && two.disc == 2)

        // Every remaining two-disc set in the library, spelled its own way.
        // These are the ones a wrong rule splits into half-films each, so they
        // are named here rather than described.
        for (first, second) in [("Radial Tension 2 [Disc1]", "Radial Tension 2 [Disc2]"),
                                ("Amber Vale Gathering {Disc 1}", "Amber Vale Gathering {Disc 2}"),
                                ("Teenage Stargazers 5 (disc 1)", "Teenage Stargazers 5 (disc 2)"),
                                ("S&S2_D1", "S&S2_D2"),
                                ("BOOBAHOLICS_ANONYMOUS_6_DISC_1", "BOOBAHOLICS_ANONYMOUS_6_DISC_2")] {
            let a = parse(first), b = parse(second)
            assert(a.volume == b.volume && normalize(a.base) == normalize(b.base),
                   "\(first) and \(second) are one film")
            assert(a.disc == 1 && b.disc == 2, "\(first): disc numbers read")
        }
        // The reason the marker needs a separator in front of it.
        assert(parse("ABCD1").disc == nil, "a name that merely ends in cd1 is not disc 1")

        assert(normalize("RIVER_ROAD") == normalize("River Road"))
        assert(seriesName(fromFolder: "River Road 1-7") == "River Road")
        assert(seriesName(fromFolder: "Harbour 4-9") == "Harbour")
        assert(seriesName(fromFolder: "Paper Dolls 1-12") == "Paper Dolls")
        // A title that simply ends in a number is not a range, but stripping it
        // is harmless here: it only ever names the collection, and a folder
        // reaching this point holds several films.
        assert(!seriesName(fromFolder: "Chapter House 12").isEmpty)

        // MARK: proposing
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("split-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        func project(_ name: String, discs: [String], inSource: Bool = true) -> DVDProject {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let holder = inSource
                ? folder.appendingPathComponent("Source", isDirectory: true) : folder
            try? fm.createDirectory(at: holder, withIntermediateDirectories: true)
            let project = DVDProject(folderURL: folder)
            var sources: [DVDSource] = []
            for disc in discs {
                let url = holder.appendingPathComponent(disc)
                try? Data(disc.utf8).write(to: url)
                sources.append(DVDSource(kind: .iso, url: url))
            }
            project.source = sources.first
            project.additionalSources = Array(sources.dropFirst())
            return project
        }

        // A genuine two-disc set proposes nothing at all.
        assert(propose(project: project("Harbour Lights 6",
                                        discs: ["HARBOUR_LIGHTS_06_DISC_ONE.ISO",
                                                "HARBOUR_LIGHTS_6_DISC_TWO.ISO"])) == nil,
               "two discs of one film are already a project")
        // So does an ordinary single-disc project.
        assert(propose(project: project("Coastline 10", discs: ["COASTLINE_10.ISO"])) == nil)
        // And a folder whose discs disagree about what series they are.
        assert(propose(project: project("Mixed Bag",
                                        discs: ["COASTLINE_2.ISO", "CHAPTER_HOUSE_3.ISO"])) == nil,
               "a mixed folder is a filing decision, not a series")

        let ass = project("River Road 1-7", discs: (1...7).map {
            $0 == 1 ? "RIVER_ROAD.ISO" : "RIVER_ROAD_\($0).ISO"
        })
        guard let plan = propose(project: ass) else { return assertionFailure("7 films, 7 projects") }
        assert(plan.members.count == 7)
        assert(plan.collectionName == "River Road")
        assert(plan.destination.lastPathComponent == "! River Road")
        assert(plan.members.first?.name == "River Road 1",
               "the unnumbered disc is the first film")
        assert(plan.members.allSatisfy { $0.sources.count == 1 })

        // The set-inside-a-series case: six films, four of them two discs.
        let jb = project("Harbour 4-9", discs: (4...7).flatMap {
            ["Harbour \($0) d1.iso", "Harbour \($0) d2.iso"]
        } + ["Harbour 8.iso", "Harbour 9.iso"], inSource: false)
        // Loose artwork, numbered the other way round from a disc name.
        for volume in 4...9 {
            for tag in ["aposter", "afanart"] {
                try? Data("art".utf8).write(to: jb.folderURL
                    .appendingPathComponent("JB\(volume)-\(tag).jpg"))
            }
        }
        try? Data("log".utf8).write(to: jb.folderURL.appendingPathComponent("eventlog.txt"))
        guard let jbPlan = propose(project: jb) else { return assertionFailure("six films") }
        assert(jbPlan.members.count == 6, "six films, not ten discs")
        assert(jbPlan.members.first { $0.volume == 4 }?.sources.count == 2,
               "both discs of film 4 stay in one project")
        assert(jbPlan.members.first { $0.volume == 8 }?.sources.count == 1)
        assert(jbPlan.members.allSatisfy { $0.artwork.count == 2 },
               "JB<N> artwork goes to film N")
        assert(jbPlan.members.allSatisfy { m in
            m.artwork.allSatisfy { $0.lastPathComponent.hasPrefix("JB\(m.volume)-") }
        }, "and to the right one")

        // A file naming a film that isn't here means the reading is wrong.
        try? Data("x".utf8).write(to: jb.folderURL.appendingPathComponent("JB12-aposter.jpg"))
        assert(propose(project: jb)?.members.allSatisfy { $0.artwork.isEmpty } == true,
               "all or nothing — one unexplained number stops the whole claim")
        try? fm.removeItem(at: jb.folderURL.appendingPathComponent("JB12-aposter.jpg"))

        // MARK: doing it
        // A scan is a permanent fact about a disc; it has to follow the disc.
        let scan = ProjectLayout.scanFile(of: ass.folderURL, disc: "RIVER_ROAD_2")
        try? fm.createDirectory(at: ProjectLayout.metadataFolder(of: ass.folderURL),
                                withIntermediateDirectories: true)
        try? Data("{}".utf8).write(to: scan)
        try? Data("mds".utf8).write(to: ass.folderURL
            .appendingPathComponent("Source/RIVER_ROAD_2.MDS"))

        let done = apply(plan)
        assert(done.problems.isEmpty, "\(done.problems)")
        assert(done.created.count == 7)
        assert(!fm.fileExists(atPath: ass.folderURL.path), "the old folder name is gone")
        let collection = root.appendingPathComponent("! River Road", isDirectory: true)
        assert(fm.fileExists(atPath: collection.path))
        let film2 = collection.appendingPathComponent("River Road 2", isDirectory: true)
        assert(fm.fileExists(atPath: film2.appendingPathComponent("Source/RIVER_ROAD_2.ISO").path),
               "a disc that lived in Source/ stays in Source/")
        assert(fm.fileExists(atPath: film2.appendingPathComponent("Source/RIVER_ROAD_2.MDS").path),
               "the .MDS follows its ISO")
        assert(fm.fileExists(atPath: ProjectLayout.scanFile(of: film2, disc: "RIVER_ROAD_2").path),
               "and so does the scan")
        assert(done.relocations.count == 7)

        // The scanner must now read back exactly what was written — this is the
        // half that already existed, and the only proof the two halves agree.
        let read = DVDLibraryScanner().scanLibrary(root: root)
            .filter { $0.collection == "River Road" }
        assert(read.count == 7, "seven projects, not one folder — got \(read.count)")
        assert(Set(read.compactMap { $0.source?.url.lastPathComponent }).count == 7,
               "each project found its own disc")

        // Refusing a collision rather than merging into it.
        let clash = project("River Road 8-9", discs: ["RIVER_ROAD_8.ISO", "RIVER_ROAD_9.ISO"])
        var clashPlan = propose(project: clash)!
        clashPlan = Plan(parent: clashPlan.parent, collectionName: "River Road",
                         destination: collection, members: clashPlan.members)
        let refused = apply(clashPlan)
        assert(refused.created.isEmpty && refused.problems.count == 1)
        assert(fm.fileExists(atPath: clash.folderURL.path), "and leaves the folder alone")
    }
}
#endif
