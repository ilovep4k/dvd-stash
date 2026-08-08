import Foundation

/// One scene somebody marked on a Title, and whatever exists on disk for it.
///
/// A scene is real when it is DEFINED, not when ffmpeg finishes writing it
/// (ADR 0002), so this deliberately carries both: the plan, and the file if
/// there is one yet.
struct SavedScene: Identifiable {
    let titleIndex: Int
    /// Which disc it was marked on — nil for a single-disc project. Part of
    /// `id` because two discs in one folder both have a title 1, and a shelf
    /// built with duplicate ids drops rows.
    let disc: String?
    let group: ChapterGroup
    /// What it is (or will be) called, without the post-rip resolution suffix.
    let baseName: String
    /// Best file on disk: the finished MP4 wins, the lossless master is the
    /// fallback, nil means it still only exists on the disc.
    let file: URL?
    let unit: String
    /// What the whole TITLE is. Kept as the enum, not as `unit`'s display
    /// string, because the Extras order is decided from it — and this repo has
    /// already killed the app once by pinning behaviour to a label somebody
    /// then renamed.
    let titleCategory: TitleCategory

    var id: String { "\(disc ?? "")#\(titleIndex)-\(group.range.lowerBound)" }
    var performer: String { group.performer }
    var label: String { group.category?.label ?? "\(unit) \(group.sceneNumber)" }
    /// "MP4" / "MKV" / "Disc" — what you would actually be playing.
    var format: String { file?.pathExtension.uppercased() ?? "Disc" }

    /// How far along a scene is, in the order it actually happens.
    ///
    /// Three states, and the shelf used to draw them as two: grey when there
    /// was no file and green when there was any file at all. So a lossless
    /// master — which still owes an encode and is not a deliverable — looked
    /// exactly as finished as the MP4 beside it.
    enum Delivery { case onDisc, master, finished }

    var delivery: Delivery {
        guard let file else { return .onDisc }
        return file.pathExtension.lowercased() == "mp4" ? .finished : .master
    }
    /// Anything that isn't ordinary feature material: a marked-up chapter
    /// (Intro, Credits, BTS…) or a whole title that isn't the Main one.
    let isExtra: Bool

    /// The Extras shelf order: what somebody actually goes looking for.
    /// Content first (behind-the-scenes, interviews), then promo, then the
    /// galleries, then the bookends a disc only has because it must start and
    /// stop somewhere. Most of the time nobody scrolls past the first row.
    ///
    /// Stored spellings, not labels — a rename of a `case`'s display text must
    /// not silently resort the shelf, and an unrecognised kind sorts last
    /// instead of crashing.
    static let extraOrder = ["bts", "interview", "trailer", "photoGallery", "photos",
                             "mainMenu", "menu", "intro", "credits", "outro", "legal"]

    var extraRank: Int {
        let kind = group.category?.rawValue ?? titleCategory.rawValue
        return Self.extraOrder.firstIndex(of: kind) ?? Self.extraOrder.count
    }
}

enum TitleScenes {

    /// Answers already worked out, by project folder and title.
    ///
    /// This is called from a SwiftUI body, once per title row, on every
    /// redraw. Each call parses rip-choices.json AND metadata.md off the NAS
    /// to build a session — sixteen titles is thirty-two SMB reads per frame,
    /// which is the same shape of problem that made encoding wedge the app.
    /// Invalidated wherever choices are written, so it cannot go stale.
    private static let lock = NSLock()
    private static var cache: [String: [SavedScene]] = [:]

    static func invalidate() {
        lock.lock(); cache.removeAll(); lock.unlock()
    }

    /// Everything marked on one title, in chapter order.
    ///
    /// Reads the saved choices rather than any live session, so the project
    /// page shows the same answer whether or not the ripper is open.
    static func saved(for title: HandBrakeTitle, in project: DVDProject,
                      source: DVDSource? = nil) -> [SavedScene] {
        let disc = source ?? project.source
        // The disc belongs in the key. Without it a two-ISO folder answered
        // disc 2's title 1 out of disc 1's cache entry, so the shelf showed
        // one disc's plan twice under two different discs' names.
        let key = "\(project.folderURL.path)#\(disc?.url.path ?? "")#\(title.index)"
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()
        let answer = compute(for: title, in: project, source: disc)
        lock.lock(); cache[key] = answer; lock.unlock()
        return answer
    }

    private static func compute(for title: HandBrakeTitle, in project: DVDProject,
                                source: DVDSource?) -> [SavedScene] {
        let disc = project.choicesDisc(source)
        guard let choice = RipChoicesStore.load(folder: project.folderURL,
                                                disc: disc, title: title.index),
              !(choice.boundaries.isEmpty && choice.titleCategory == nil)
        else { return [] }

        let session = ChapterRipSession(project: project, title: title, source: source)
        let category = session.titleCategory
        let files = project.sceneFiles
        var usedLabels: [String: Int] = [:]

        return session.groups.map { group in
            var nth = 1
            if let label = group.category?.label {
                nth = (usedLabels[label] ?? 0) + 1
                usedLabels[label] = nth
            }
            let base = group.outputBaseName(title: project.title, year: project.year,
                                            nth: nth, unit: category.unit)
            return SavedScene(
                titleIndex: title.index,
                disc: disc?.name,
                group: group,
                baseName: base,
                file: bestFile(for: base, unit: category.unit,
                               number: group.sceneNumber, among: files),
                unit: category.unit,
                titleCategory: category,
                isExtra: group.category != nil || category != .main)
        }
    }

    /// Everything marked on EVERY title of every disc in a project.
    ///
    /// The page used to reach these one title at a time, because it was drawn
    /// as a list of titles with their scenes underneath. It is drawn as a
    /// shelf of videos now — a title is where a video came from, not how you
    /// look for it — so the natural question became "what has this project
    /// got", and nothing could answer it.
    ///
    /// Ordered by disc, then title, then chapter: the order they were cut in,
    /// which for a single-disc project is scene 1..N.
    static func allSaved(in project: DVDProject) -> [(disc: DVDProject, scene: SavedScene,
                                                      title: HandBrakeTitle)] {
        var out: [(disc: DVDProject, scene: SavedScene, title: HandBrakeTitle)] = []
        var seen = Set<String>()
        for disc in [project] + project.discs {
            // EVERY scan the disc holds, not just the active one. `scan` is
            // whichever disc is selected right now, so a two-ISO folder showed
            // half its scenes and the other half appeared only after clicking
            // the other disc — as if the work belonged to a disc rather than
            // to the project. Scenes are the project's, however many discs it
            // took to make them.
            var scans = disc.knownScans
            // A cache entry can carry a scan with no source behind it. The
            // sentinel key finds no DVDSource, so it reads the bare keys —
            // which is what such a project has always had.
            if scans.isEmpty, let only = disc.scan { scans[URL(fileURLWithPath: "/")] = only }
            let byURL = Dictionary(disc.allSources.map { ($0.url, $0) }) { first, _ in first }
            for (url, scan) in scans.sorted(by: { $0.key.path < $1.key.path }) {
                for title in scan.titles.sorted(by: { $0.index < $1.index }) {
                    // The disc's OWN source, so each one reads its own half of
                    // rip-choices.json rather than whichever is selected.
                    for scene in saved(for: title, in: disc, source: byURL[url]) {
                        guard seen.insert("\(disc.folderURL.path)#\(scene.id)").inserted
                        else { continue }
                        out.append((disc: disc, scene: scene, title: title))
                    }
                }
            }
        }
        return out
    }

    /// Does this title have anything marked on it at all? Cheap enough to ask
    /// per row — it reads one small JSON file that the scanner has usually
    /// already warmed.
    static func hasSavedScenes(_ title: HandBrakeTitle, in project: DVDProject,
                               source: DVDSource? = nil) -> Bool {
        RipChoicesStore.load(folder: project.folderURL,
                             disc: project.choicesDisc(source ?? project.source),
                             title: title.index)
            .map { !$0.boundaries.isEmpty || $0.titleCategory != nil } ?? false
    }

    // MARK: - Matching plan to file

    /// The file this scene produced, if any. MP4 beats MKV: the master is an
    /// intermediate and the MP4 is the deliverable.
    ///
    /// Matched two ways on purpose. The exact base name is right when nothing
    /// has changed since the rip; but renaming a performer in the picker
    /// rewrites the expected name and would orphan a file that is plainly
    /// still that scene, so "<unit> N" is the fallback — the same anchor
    /// SceneRename joins on.
    static func bestFile(for baseName: String, unit: String, number: Int,
                         among files: [URL]) -> URL? {
        let ranked = files.sorted { rank($0) < rank($1) }
        let lowerBase = baseName.lowercased()
        if let exact = ranked.first(where: {
            $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(lowerBase)
        }) { return exact }
        let needle = "\(unit.lowercased()) \(number)"
        return ranked.first {
            $0.deletingPathExtension().lastPathComponent.lowercased()
                .range(of: needle + #"(\D|$)"#, options: .regularExpression) != nil
        }
    }

    /// MP4 first, then MKV, then anything else.
    private static func rank(_ url: URL) -> Int {
        switch url.pathExtension.lowercased() {
        case "mp4": 0
        case "mkv": 1
        default: 2
        }
    }
}

#if DEBUG
extension TitleScenes {
    static func selfTest() {
        let files = [
            URL(fileURLWithPath: "/p/Source/MKV/Sally - Night Shift 34 - Scene 2 - 480p.mkv"),
            URL(fileURLWithPath: "/p/Scenes/Sally - Night Shift 34 - Scene 2 - 480p.mp4"),
            URL(fileURLWithPath: "/p/Source/MKV/Selena Vane - Night Shift 34 - Scene 1 - 480p.mkv"),
            URL(fileURLWithPath: "/p/Source/MKV/BTS - Night Shift 34 - 480p.mkv"),
        ]
        // The deliverable wins over the intermediate.
        assert(bestFile(for: "Sally - Night Shift 34 - Scene 2", unit: "Scene",
                        number: 2, among: files)?.pathExtension == "mp4")
        // Exact base name, when nothing has been renamed.
        assert(bestFile(for: "Selena Vane - Night Shift 34 - Scene 1", unit: "Scene",
                        number: 1, among: files)?.lastPathComponent
               .hasPrefix("Selena Vane") == true)
        // Renamed performer: the plan says Monique now, the file still says
        // Selena Vane. "Scene 1" is what they still agree on.
        assert(bestFile(for: "Monique - Night Shift 34 - Scene 1", unit: "Scene",
                        number: 1, among: files)?.lastPathComponent
               .contains("Scene 1") == true)
        // A named extra matches on its own name, not on a scene number.
        assert(bestFile(for: "BTS - Night Shift 34", unit: "Scene",
                        number: 0, among: files)?.lastPathComponent.hasPrefix("BTS") == true)
        // Nothing ripped yet is nil, not a wrong guess.
        assert(bestFile(for: "Nobody - Other Film - Scene 9", unit: "Scene",
                        number: 9, among: files) == nil)
        // "Scene 1" must not match "Scene 10".
        let ten = [URL(fileURLWithPath: "/p/A - X - Scene 10 - 480p.mkv")]
        assert(bestFile(for: "B - X - Scene 1", unit: "Scene", number: 1, among: ten) == nil)

        // Three states, three answers. A master is NOT finished: it reads as
        // its own thing, not as the deliverable and not as nothing.
        func scene(_ file: URL?) -> SavedScene {
            SavedScene(titleIndex: 1, disc: nil,
                       group: ChapterGroup(sceneNumber: 1, range: 1...2, duration: 60,
                                           performers: [], category: nil),
                       baseName: "X", file: file, unit: "Scene",
                       titleCategory: .main, isExtra: false)
        }
        let states = [scene(nil).delivery,
                      scene(URL(fileURLWithPath: "/p/Source/MKV/X.mkv")).delivery,
                      scene(URL(fileURLWithPath: "/p/Scenes/X.mp4")).delivery]
        assert(Set(states).count == 3, "on the disc, a master, and done are three states")
        assert(states[2] == .finished && states[1] == .master)

        // Every kind that can reach the Extras shelf has a place in the order.
        // Miss one and it sorts last by accident, which looks like a decision.
        let order = SavedScene.extraOrder
        for category in ChapterCategory.allCases where category.isRipped {
            assert(order.contains(category.rawValue),
                   "a chapter kind that gets ripped must be placed in the Extras order")
        }
        for category in TitleCategory.allCases where category != .main {
            assert(order.contains(category.rawValue),
                   "a title kind that isn't the feature must be placed in the Extras order")
        }
        // Content outranks bookends — the point of the ordering.
        assert(order.firstIndex(of: TitleCategory.bts.rawValue)!
               < order.firstIndex(of: TitleCategory.intro.rawValue)!)
    }
}
#endif
