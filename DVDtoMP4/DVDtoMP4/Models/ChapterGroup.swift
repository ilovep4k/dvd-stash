import Foundation
import Observation

// Chapter-group ripping: the user marks which chapters START a scene, groups
// derive from those boundaries, and the whole title rips ONCE (lossless
// MakeMKV pass) before each group is cut out with ffmpeg -c copy.

/// Per-title scene-group choices, stored in the PROJECT FOLDER as
/// rip-choices.json keyed by title ("t1", "t37").
///
/// This is the only thing the app stores that isn't derived — boundaries and
/// performer names are human decisions worth hours. It used to live in
/// Application Support in one blob keyed by "<absolute path>#t<title>", which
/// meant the work was lost by reinstalling the app, and silently orphaned by
/// mounting the NAS anywhere else or opening the library from another Mac. In
/// the folder, keyed by title alone, it travels with the project and needs no
/// path to be correct.
///
/// The old blob is still read, and any entry found there for a project is
/// migrated into that project on first touch.
enum RipChoicesStore {
    struct Choice: Codable {
        var boundaries: [Int]
        var performers: [String: String]         // legacy: start → single name
        var performerLists: [String: [String]]?  // start → all names (current)
        var ignoreFrom: Int?                     // outro cut point (nil = keep all)
        /// What a chapter IS, when it isn't ordinary scene material —
        /// chapter number → ChapterCategory. Absent means scene material.
        var chapterCategories: [String: String]?
        /// Where the user scrubbed each chapter to, in seconds past its start.
        /// Remembered because the frame they stopped on is the one that SHOWS
        /// the scene — the chapter's own first frame is the fade-in.
        var scrubOffsets: [String: Int]?
        /// What the WHOLE title is — Main, BTS, Interview, DVD Photos, Menu.
        /// Absent means Main, so every project written before this existed
        /// reads as what it was.
        var titleCategory: String?
    }

    /// The legacy Application Support blob. Read-only now, apart from renames.
    private static var legacyFileURL: URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))
            .map { $0.appendingPathComponent("DVDtoMP4", isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("rip-choices.json")
    }

    /// Which disc inside a shared folder these choices belong to.
    ///
    /// Four projects in this library keep two ISOs in ONE `Source/` folder,
    /// and the choices file sits at the project ROOT keyed by title alone —
    /// so disc 2's title 1 and disc 1's title 1 were the same record. Opening
    /// the second disc showed the first disc's boundaries and performers, and
    /// saving over them was silent data loss.
    ///
    /// `isFirst` is what lets the keys already on disk keep working. Choices
    /// written before this existed cannot say which disc they were for, so the
    /// first disc claims them and the others start empty. Claiming them for
    /// every disc is precisely the bug.
    struct Disc {
        let name: String
        let isFirst: Bool
    }

    static func projectFileURL(_ folder: URL) -> URL {
        folder.appendingPathComponent("rip-choices.json")
    }

    /// Not private: the self-test's whole job is to prove two discs get two
    /// keys, which it can only do by asking.
    static func storageKey(_ title: Int, _ disc: Disc?) -> String {
        guard let disc else { return "t\(title)" }
        return "\(disc.name)#t\(title)"
    }
    private static func legacyKey(_ folder: URL, _ title: Int) -> String { "\(folder.path)#t\(title)" }

    /// Memoised reads. `load` is called from a SwiftUI view body — `isDone`
    /// for the Scenes step is inside the action grid — so it runs on every
    /// re-render of the project page, and a re-render is free while a read off
    /// the NAS is not.
    ///
    /// It is worst for a project with no choices yet, which is every project
    /// somebody is about to look up metadata for: the project read MISSES
    /// (a round trip over SMB to be told the file isn't there) and THEN the
    /// legacy blob is read and JSON-decoded as well. Two file operations and a
    /// decode, per render. Opening the metadata browser re-renders on every
    /// status change a page load produces, which is how a lookup that the
    /// network answers in 300 ms took minutes on screen.
    ///
    /// Invalidated on every write below, and every write goes through this
    /// type. ponytail: no mtime check — an edit made by another machine while
    /// this one has the project open stays stale until relaunch, the same
    /// trade the library cache already makes.
    private static let cacheLock = NSLock()
    private static var projectCache: [String: [String: Choice]] = [:]
    private static var legacyCache: [String: Choice]?

    static func invalidate() {
        cacheLock.lock()
        projectCache.removeAll()
        legacyCache = nil
        cacheLock.unlock()
    }

    private static func legacyAll() -> [String: Choice] {
        cacheLock.lock()
        if let hit = legacyCache { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let dict = (try? Data(contentsOf: legacyFileURL))
            .flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? [:]
        cacheLock.lock(); legacyCache = dict; cacheLock.unlock()
        return dict
    }

    private static func projectAll(_ folder: URL) -> [String: Choice] {
        let key = folder.path
        cacheLock.lock()
        if let hit = projectCache[key] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        // A missing file caches as [:] deliberately — "this project has no
        // choices" is an answer worth remembering, and it is the answer that
        // was costing the most.
        let dict = (try? Data(contentsOf: projectFileURL(folder)))
            .flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? [:]
        cacheLock.lock(); projectCache[key] = dict; cacheLock.unlock()
        return dict
    }

    static func load(folder: URL, disc: Disc?, title: Int) -> Choice? {
        let all = projectAll(folder)
        if let hit = all[storageKey(title, disc)] { return hit }
        // ponytail: the bare key is left where it is rather than migrated.
        // It is only ever reachable by the first disc, so it cannot leak into
        // another one, and rewriting a user's boundaries to tidy a file is a
        // worse trade than one redundant entry.
        if disc?.isFirst == true, let bare = all[storageKey(title, nil)] { return bare }
        guard disc == nil || disc?.isFirst == true else { return nil }
        // Not in the folder yet — pull it over from the old blob and keep it.
        if let legacy = legacyAll()[legacyKey(folder, title)] {
            save(legacy, folder: folder, disc: disc, title: title)
            return legacy
        }
        return nil
    }

    static func save(_ choice: Choice, folder: URL, disc: Disc?, title: Int) {
        // Anything derived from these choices is now wrong.
        TitleScenes.invalidate()
        // AFTER the write, not before: `projectAll` below re-fills the memo
        // with the pre-write contents, so clearing it first left the stale
        // dictionary cached and the save invisible. The self-test caught this.
        defer { invalidate() }
        var dict = projectAll(folder)
        dict[storageKey(title, disc)] = choice
        guard let data = try? JSONEncoder().encode(dict) else { return }
        // Falls back to the old blob if the library is read-only or offline, so
        // a disconnected NAS costs the user their edits at worst temporarily
        // rather than dropping them on the floor.
        do {
            try data.write(to: projectFileURL(folder), options: .atomic)
            AppleDouble.strip(projectFileURL(folder))
        } catch {
            var legacy = legacyAll()
            legacy[legacyKey(folder, title)] = choice
            if let blob = try? JSONEncoder().encode(legacy) {
                try? blob.write(to: legacyFileURL, options: .atomic)
            }
        }
    }

    /// Migrate every legacy entry for a project into its folder. Called when a
    /// project is opened so the move happens without the user doing anything.
    @discardableResult
    static func migrateLegacy(for folder: URL) -> Int {
        defer { invalidate() }
        let prefix = folder.path + "#t"
        let mine = legacyAll().filter { $0.key.hasPrefix(prefix) }
        guard !mine.isEmpty else { return 0 }
        var dict = projectAll(folder)
        var moved = 0
        for (key, choice) in mine {
            let title = String(key.dropFirst(prefix.count))
            if dict["t" + title] == nil { dict["t" + title] = choice; moved += 1 }
        }
        guard moved > 0, let data = try? JSONEncoder().encode(dict) else { return 0 }
        try? data.write(to: projectFileURL(folder), options: .atomic)
        AppleDouble.strip(projectFileURL(folder))
        return moved
    }

    /// Follow a renamed project. The key is the folder PATH, so without this
    /// every scene boundary and performer the user set is silently orphaned
    /// the moment the folder is renamed.
    /// Only the LEGACY blob needs this. The project file is inside the folder,
    /// so a rename carries it along with everything else — which is the whole
    /// reason for moving it there.
    #if DEBUG
    /// The one way the memo can be wrong: a save that the page never sees.
    /// The boundaries land on disk, `load` keeps answering from a cache taken
    /// before the write, and it reads as "Save did nothing". Asserts the
    /// RELATIONSHIP — write then read — not any particular cache shape.
    ///
    /// The empty read comes FIRST on purpose: caching "this project has no
    /// choices" is the case that was costing the most, so it is the case most
    /// worth proving a write can displace.
    static func cacheSelfTest() {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ripchoices-selftest", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder); invalidate() }

        invalidate()
        assert(load(folder: folder, disc: nil, title: 1) == nil,
               "a folder with no rip-choices.json has no choices")
        save(Choice(boundaries: [2], performers: [:]), folder: folder, disc: nil, title: 1)
        assert(load(folder: folder, disc: nil, title: 1)?.boundaries == [2],
               "a save must be visible through the memo")
    }
    #endif

    static func relocate(from old: URL, to new: URL) {
        defer { invalidate() }
        var dict = legacyAll()
        let prefix = old.path + "#t"
        let moved = dict.keys.filter { $0.hasPrefix(prefix) }
        guard !moved.isEmpty else { return }
        for oldKey in moved {
            let suffix = oldKey.dropFirst(old.path.count)
            dict[new.path + suffix] = dict.removeValue(forKey: oldKey)
        }
        if let data = try? JSONEncoder().encode(dict) {
            try? data.write(to: legacyFileURL, options: .atomic)
        }
    }
}

/// What a chapter IS, when it isn't ordinary scene material.
///
/// A DVD title is not all film: it opens with a studio trailer, it can carry a
/// promo bumper dropped in between two scenes, and it ends in credits. Those
/// were previously handled by two blunt instruments — chapters before the first
/// scene start silently vanished, and one `ignoreFrom` cut off the tail — which
/// meant an intro could only be dropped, never kept and named, and garbage in
/// the MIDDLE of a title had nowhere to go at all.
/// Everything here except `ignore` is still RIPPED — it just isn't a numbered
/// scene. That distinction is the whole point: a studio trailer filed as
/// "Scene 1" pushes every real scene one out of step with the IAFD breakdown
/// they are named from, and deleting it loses content that is worth keeping.
enum ChapterCategory: String, Codable, CaseIterable {
    case intro
    case trailer
    case credits
    case bts
    case interview
    case photoGallery
    case mainMenu
    case legal
    /// Not ripped at all. Shown ghosted so a dropped chapter stays VISIBLE
    /// rather than simply absent — the failure mode of the old behaviour,
    /// where chapters before the first scene start silently vanished.
    case ignore

    var label: String {
        switch self {
        case .intro: "Intro"
        case .trailer: "Trailer"
        case .credits: "Credits"
        case .bts: "BTS"
        case .interview: "Interview"
        case .photoGallery: "Slide Show"
        case .mainMenu: "Main Menu"
        case .legal: "Legal"
        case .ignore: "Ignore"
        }
    }

    var symbol: String {
        switch self {
        case .intro: "arrow.right.to.line"
        case .trailer: "megaphone"
        case .credits: "text.append"
        case .bts: "camera"
        case .interview: "mic"
        case .photoGallery: "photo.on.rectangle"
        case .mainMenu: "menucard"
        case .legal: "exclamationmark.shield"
        case .ignore: "eye.slash"
        }
    }

    /// Does this get its own file? Everything but `ignore`.
    var isRipped: Bool { self != .ignore }

    /// The ones offered in the chip menu, in the order a person thinks of them.
    static let offered: [ChapterCategory] =
        [.intro, .trailer, .credits, .bts, .interview, .photoGallery, .mainMenu, .legal, .ignore]
}

/// Turning a store's scene list into chapter boundaries.
///
/// AdultEmpire names each scene's preview stills with their absolute timecode
/// in the film (`477389_00180_720b.jpg` = 180 s), so the FIRST still of a
/// scene is an upper bound on where that scene begins. That is a measurement,
/// where the fade-in detector is an inference — and it arrives before the disc
/// has been read at all.
///
/// An upper bound, not a start: the still is taken somewhere inside the scene,
/// never before it. So the chapter to mark is the last one that begins at or
/// before the bound, which is the same reasoning a person applies looking at
/// chips.
enum SceneStartMapping {

    /// Chapter numbers to mark as scene starts, from timecodes in seconds.
    ///
    /// `chapterDurations` is every chapter in order, so chapter N starts at the
    /// sum of the ones before it.
    static func boundaries(forStarts seconds: [Int], chapterDurations: [Double]) -> [Int] {
        guard !chapterDurations.isEmpty else { return [] }
        var startOf: [Double] = []
        var running = 0.0
        for duration in chapterDurations {
            startOf.append(running)
            running += duration
        }
        var found: [Int] = []
        for bound in seconds.sorted() {
            // The last chapter that has begun by then. A bound before the first
            // chapter ends still means chapter 1.
            guard let index = startOf.lastIndex(where: { $0 <= Double(bound) }) else { continue }
            let chapter = index + 1
            if !found.contains(chapter) { found.append(chapter) }
        }
        return found
    }

    #if DEBUG
    /// Pinned to Night Shift 34, measured on both sides.
    static func selfTest() {
        // The disc's real chapter durations, from its scan record.
        let chapters: [Double] = [63, 279, 219, 123, 356, 51, 330, 90, 140, 616, 24, 285,
                                  77, 37, 224, 68, 271, 115, 71, 526, 43, 568, 49, 420, 157, 7]
        // AdultEmpire's five scenes, from the first preview still of each.
        let derived = boundaries(forStarts: [180, 1230, 2370, 3100, 4130],
                                 chapterDurations: chapters)
        assert(derived == [2, 7, 12, 17, 22], "\(derived)")

        // And the point of the whole exercise: every one of those is a
        // boundary the user picked BY HAND for this disc, from the chips —
        // [1, 2, 5, 7, 10, 12, 17, 20, 22, 24]. They marked more scenes than
        // AdultEmpire lists, so this is a starting point rather than an
        // answer, but it is not a guess.
        let byHand: Set<Int> = [1, 2, 5, 7, 10, 12, 17, 20, 22, 24]
        assert(Set(derived).isSubset(of: byHand), "\(derived) vs \(byHand)")

        // A timecode inside chapter 1 is chapter 1, not "before the disc".
        assert(boundaries(forStarts: [0], chapterDurations: chapters) == [1])
        assert(boundaries(forStarts: [10], chapterDurations: chapters) == [1])
        // Two scenes inside one chapter can only mark it once.
        assert(boundaries(forStarts: [70, 80], chapterDurations: chapters) == [2])
        // Past the end clamps to the last chapter rather than running off it.
        assert(boundaries(forStarts: [999_999], chapterDurations: chapters) == [26])
        assert(boundaries(forStarts: [100], chapterDurations: []).isEmpty)
    }
    #endif
}

/// The unified classification of a whole title: what it IS, in one list.
///
/// This consolidates the old split between TitleRole (for ripping decisions)
/// and TitleCategory (for output naming). Every title is one of these, shown
/// the same way everywhere — detail page pill and Scene Ripper menu.
///
/// ponytail: two-store-one-concept. Reads from both TitleRoleChoice and
/// TitleCategory in rip-choices.json; writes both so the stores stay in sync.
/// TitleRole.propose() is unchanged (the feature gets marked Feature, extras
/// go to Extra, everything else is Extra). The mapping is: feature→.feature,
/// junk→.junk, everything else→.extra. Upgrade when a title's stored role or
/// category changes semantically — check DiscScanStore and ChapterGroup.swift
/// for the self-tests.
enum TitleKind: String, CaseIterable {
    case feature                    // "Main Title" — the feature
    case scene                      // "Bonus Scene" — worth ripping as Extra
    case bts                        // Behind-the-scenes
    case interview                  // Performer interview
    case trailer                    // Movie trailer
    case intro                      // Studio intro/opening
    case outro                      // Closing/outro
    case credits                    // Credits roll
    case slideshow                  // Photo gallery (stills, not video)
    case menu                       // Menu loop (whole title in one piece)
    case junk                       // Ignored — hidden from display by default

    var label: String {
        switch self {
        case .feature: "Main Title"
        case .scene: "Bonus Scene"
        case .bts: "BTS"
        case .interview: "Interview"
        case .trailer: "Trailer"
        case .intro: "Intro"
        case .outro: "Outro"
        case .credits: "Credits"
        case .slideshow: "Slide Show"
        case .menu: "Menu"
        case .junk: "Ignore"
        }
    }

    var symbol: String {
        switch self {
        case .feature: "star.fill"
        case .scene: "film"
        case .bts: "camera"
        case .interview: "mic"
        case .trailer: "megaphone"
        case .intro: "arrow.right.to.line"
        case .outro: "arrow.left.to.line"
        case .credits: "text.append"
        case .slideshow: "photo.on.rectangle.angled"
        case .menu: "menucard"
        case .junk: "eye.slash"
        }
    }

    /// What a single output from this title is called: "Scene" for feature/scene,
    /// or the title's own label for everything else (Interview, BTS, etc.).
    var unit: String {
        switch self {
        case .feature, .scene: "Scene"
        default: label
        }
    }

    /// Saved whole, in one piece, with no scene marking at all.
    var isWholeTitle: Bool { self == .menu }

    /// Stills, not video: snapshotting frames rather than choosing chapter boundaries.
    var isPhotos: Bool { self == .slideshow }

    /// Does this title get cut into numbered parts at all?
    var marksScenes: Bool { !isWholeTitle && !isPhotos }

    /// Derived TitleRole for ripping decisions. Unchanged by the unification.
    var role: TitleRole {
        switch self {
        case .feature: .feature
        case .junk: .junk
        default: .extra
        }
    }

    /// The TitleCategory spelling for storage compatibility — maps .junk to nil
    /// so old rip-choices.json files decode correctly.
    var categoryValue: String? {
        switch self {
        case .feature: "main"
        case .scene: "main"  // scene is an extra that is worth ripping
        case .bts: "bts"
        case .interview: "interview"
        case .trailer: "trailer"
        case .intro: "intro"
        case .outro: "outro"
        case .credits: "credits"
        case .slideshow: "photos"
        case .menu: "menu"
        case .junk: nil
        }
    }

    /// Read the Kind back out of the stored (role, category) pair.
    ///
    /// The two halves answer different questions and NEITHER alone is enough.
    /// Category says what a title is — but "main" is stored by both the
    /// feature and a bonus scene, since both cut into "Scene N". Role says
    /// whether it gets ripped — but every named extra shares one role. So the
    /// order below is the whole of it, and each rung exists because getting it
    /// wrong loses something real:
    ///
    ///  1. Junk wins outright. It is a rip decision, and a title the user
    ///     hid must not come back rippable because rip-choices.json still
    ///     remembers it was once marked Interview. Losing it costs a disc
    ///     pass on a title somebody explicitly said to skip.
    ///  2. A category that names a KIND is that kind.
    ///  3. "main" (or nothing) is the feature or a bonus scene, and only the
    ///     role can tell them apart. This is what the self-test caught: the
    ///     round trip sent `.scene` out as (extra, "main") and read it back
    ///     as `.feature`, so every bonus scene became the main title.
    ///  4. An unrecognised category falls back on the ROLE, never on
    ///     `.feature`. A future spelling, or a typo, should not promote a
    ///     title to the feature of its disc.
    static func from(role: TitleRole?, category: String?) -> TitleKind {
        if role == .junk { return .junk }
        let fromRole: TitleKind = role == .feature ? .feature : .scene
        switch category {
        case "bts": return .bts
        case "interview": return .interview
        case "trailer": return .trailer
        case "intro": return .intro
        case "outro": return .outro
        case "credits": return .credits
        case "photos": return .slideshow
        case "menu": return .menu
        case "main", nil: return fromRole
        default: return fromRole
        }
    }

    #if DEBUG
    static func selfTest() {
        // Every TitleKind round-trips through storage.
        for kind in TitleKind.allCases {
            let stored = (role: kind.role, category: kind.categoryValue)
            let restored = TitleKind.from(role: stored.role, category: stored.category)
            assert(restored == kind, "TitleKind \(kind) → (\(String(describing: stored.role)), \(String(describing: stored.category))) → \(restored)")
        }

        // Feature/junk/uncategorized decide solely by role.
        assert(TitleKind.from(role: .feature, category: nil) == .feature)
        assert(TitleKind.from(role: .junk, category: nil) == .junk)
        assert(TitleKind.from(role: .extra, category: nil) == .scene)

        // A category that NAMES a kind beats the role it was stored with.
        assert(TitleKind.from(role: .feature, category: "bts") == .bts)

        // …except Junk, which is a rip decision and outranks everything. A
        // title the user hid must not come back rippable because
        // rip-choices.json still remembers it was once marked Interview.
        assert(TitleKind.from(role: .junk, category: "interview") == .junk)

        // "main" is stored by BOTH the feature and a bonus scene — they cut
        // into the same unit — so only the role separates them. Reading both
        // as .feature turned every bonus scene into the main title of its
        // disc; the round-trip loop above is what caught it.
        assert(TitleKind.from(role: .feature, category: "main") == .feature)
        assert(TitleKind.from(role: .extra, category: "main") == .scene)

        // An unknown category falls back on the role, never on .feature: a
        // future spelling must not promote a title to its disc's feature.
        assert(TitleKind.from(role: .extra, category: "something-new") == .scene)
        assert(TitleKind.from(role: .junk, category: "something-new") == .junk)

        // Units and roles round-trip correctly.
        //
        // Stated as RELATIONSHIPS, never as literals. `unit` is a display
        // string that a rename can change at any time, and this self-test runs
        // inside ChapterRipSession.init — an assert on "Slide Show" is not a
        // failing test, it is an app that SIGTRAPs the moment anybody opens the
        // Scene Ripper. That has already cost this project three crashes.
        assert(TitleKind.feature.unit == TitleKind.scene.unit,
               "a bonus scene is still cut into the same unit as the feature")
        assert(TitleKind.interview.unit == TitleKind.interview.label,
               "a named kind names its own outputs")
        assert(TitleKind.feature.role == .feature)
        assert(TitleKind.scene.role == .extra)
        assert(TitleKind.junk.role == .junk)

        // Special properties.
        assert(TitleKind.menu.isWholeTitle && !TitleKind.menu.marksScenes)
        assert(TitleKind.slideshow.isPhotos && !TitleKind.slideshow.marksScenes)
        assert(TitleKind.feature.marksScenes && !TitleKind.feature.isPhotos && !TitleKind.feature.isWholeTitle)

        // The scene breakdown describes the feature and NOTHING else. Stated
        // as "exactly one kind takes it" rather than by naming that kind
        // twice, so adding a kind can't quietly opt itself in.
        assert(TitleKind.allCases.filter(ChapterRipSession.breakdownApplies(to:)) == [.feature],
               "the breakdown is the feature's cast, not the disc's")
    }
    #endif
}

/// What a whole TITLE is, as opposed to what one chapter inside it is.
///
/// A disc's second title is usually not a shorter feature — it is the BTS
/// reel, the interview, the photo gallery, the menu loop. Saying so once at
/// the title level beats marking every chapter inside it, and it changes what
/// the outputs are called: a title marked Interview cuts into "Interview 1,
/// Interview 2", not "Scene 1, Scene 2".
enum TitleCategory: String, Codable, CaseIterable {
    case main
    case bts
    case interview
    case intro
    case outro
    case trailer
    case credits
    case photos
    case menu

    /// `photos` is the stored spelling — kept so every rip-choices.json
    /// already on disk decodes — but everything says Slide Show, which is what
    /// the discs themselves call it.
    static let slideshow = TitleCategory.photos

    var label: String {
        switch self {
        case .main: "Main"
        case .bts: "BTS"
        case .interview: "Interview"
        case .intro: "Intro"
        case .outro: "Outro"
        case .trailer: "Trailer"
        case .credits: "Credits"
        case .photos: "Slide Show"
        case .menu: "Menu"
        }
    }

    var symbol: String {
        switch self {
        case .main: "film"
        case .bts: "camera"
        case .interview: "mic"
        case .intro: "arrow.right.to.line"
        case .outro: "arrow.left.to.line"
        case .trailer: "megaphone"
        case .credits: "text.append"
        case .photos: "photo.on.rectangle.angled"
        case .menu: "menucard"
        }
    }

    /// What ONE output out of this title is called. The whole point of the
    /// setting: chapters still group exactly as they do for a feature, the
    /// word just stops being "Scene".
    var unit: String { self == .main ? "Scene" : label }

    /// Saved whole, in one piece, with no scene marking at all — a menu loop
    /// has no scenes to find and cutting it up would only produce fragments.
    var isWholeTitle: Bool { self == .menu }

    /// Stills, not video: this title is a photo gallery, so the work is
    /// snapshotting frames rather than choosing chapter boundaries.
    var isPhotos: Bool { self == .photos }

    /// Does this title get cut into numbered parts at all?
    var marksScenes: Bool { !isWholeTitle && !isPhotos }
}

struct ChapterGroup: Identifiable {
    let sceneNumber: Int            // 1-based, in chapter order
    let range: ClosedRange<Int>     // 1-based chapter numbers
    let duration: Double
    var performers: [String]        // one field each in the Scene Ripper
    /// nil for ordinary scenes; intro/outro for the named bookends.
    var category: ChapterCategory?

    /// Joined non-empty names — what lands in the output filename.
    ///
    /// Preferred performers lead. A scene with three women in it is filed
    /// under the one you went looking for, and the rest follow in the order
    /// the breakdown credited them — the same rule the metadata writers
    /// already use for cast lists, applied to the name on disk.
    ///
    /// Stable within each half: two preferred names keep their credited order
    /// relative to each other, so the filename doesn't reshuffle on a change
    /// to the preferred list that has nothing to do with this scene.
    var performer: String {
        Self.ordered(performers.filter { !$0.isEmpty }, preferred: Self.preferredNames())
            .joined(separator: " & ")
    }

    /// Preferred first, each half keeping its credited order.
    static func ordered(_ names: [String], preferred: Set<String>) -> [String] {
        guard !preferred.isEmpty else { return names }
        return names.filter { preferred.contains($0.lowercased()) }
            + names.filter { !preferred.contains($0.lowercased()) }
    }

    /// Where the preferred set comes from, as a hook rather than a direct
    /// call to the store.
    ///
    /// The naming self-test asserts exact filenames, and it runs in a DEBUG
    /// build where a failing assert is not a red test but a SIGTRAP. Reading
    /// the live store here would make those asserts depend on the user's own
    /// preferred list: today "Sally" and "Molly Smith" are not in it and the
    /// test passes, and the day somebody adds "Sally" the app dies on every
    /// chapter rip. That is the same shape as the three crashes this file
    /// already carries warnings about, so the test supplies its own set.
    static var preferredNames: () -> Set<String> = { PerformerStore.shared.preferredLowercased }

    /// What this group is called in the UI and in the output filename.
    var label: String {
        category?.label ?? "Scene \(sceneNumber)"
    }

    /// The output filename stem, before the post-rip `, 480p` suffix.
    ///
    /// A scene is somebody's: `Selena Vane - Night Shift 34 - Scene 2`.
    /// A named extra is nobody's — an intro, the credits, a BTS reel — so the
    /// category takes the performer's place and the performer is dropped
    /// entirely: `Intro - Night Shift 34`. It has to OVERRULE the performer
    /// rather than fall back on one, because a group keeps whoever was pinned
    /// to that chapter back when it was still a scene start, so the name is
    /// usually still sitting there.
    ///
    /// `nth` disambiguates repeats: a disc with two BTS runs would otherwise
    /// write both to one filename and the second would overwrite the first.
    ///
    /// `unit` is what one output out of this title is called, from the title's
    /// own category — "Scene 2" on the feature, "Interview 2" on the interview
    /// title. The chapters group identically either way; only the word changes.
    func outputBaseName(title: String, year: Int?, nth: Int = 1,
                        unit: String = "Scene") -> String {
        var base = ""
        if let category {
            base = category.label + (nth > 1 ? " \(nth)" : "") + " - " + title
            if let year { base += " (\(year))" }
        } else {
            let performer = performer.trimmingCharacters(in: .whitespaces)
            if !performer.isEmpty { base = performer + " - " }
            base += title
            if let year { base += " (\(year))" }
            // A number, never a category — a studio trailer filed as "Scene 1"
            // pushes every real scene one out of step with the breakdown it is
            // named from.
            base += " - \(unit) \(sceneNumber)"
        }
        return base.replacingOccurrences(of: "/", with: "-")
    }

    var id: Int { range.lowerBound }
}

#if DEBUG
extension ChapterGroup {
    static func namingSelfTest() {
        // Fixed, so nothing here depends on what is in the user's own
        // preferred-performers list. See `preferredNames`.
        let live = ChapterGroup.preferredNames
        ChapterGroup.preferredNames = { [] }
        defer { ChapterGroup.preferredNames = live }

        // Preferred names lead; everyone else keeps the order the breakdown
        // credited them in, and two preferred names keep their order relative
        // to each other — so adding an unrelated name to the list can never
        // reshuffle a filename it has nothing to do with.
        assert(ordered(["A", "B", "C"], preferred: ["c"]) == ["C", "A", "B"])
        assert(ordered(["A", "B", "C"], preferred: ["c", "b"]) == ["B", "C", "A"])
        assert(ordered(["A", "B"], preferred: []) == ["A", "B"])
        assert(ordered(["Ann Marie", "Bo"], preferred: ["ann marie"]) == ["Ann Marie", "Bo"])

        func group(_ category: ChapterCategory?, _ names: [String], scene: Int = 1) -> ChapterGroup {
            ChapterGroup(sceneNumber: scene, range: 1...2, duration: 60,
                         performers: names, category: category)
        }
        // An ordinary scene is somebody's.
        assert(group(nil, ["Selena Vane"], scene: 2)
            .outputBaseName(title: "Night Shift 34", year: nil)
               == "Selena Vane - Night Shift 34 - Scene 2")
        assert(group(nil, ["Sally", "Molly Smith"])
            .outputBaseName(title: "Night Shift 34", year: 2005)
               == "Sally & Molly Smith - Night Shift 34 (2005) - Scene 1")
        // A named extra is not — and the stale performer must NOT survive.
        //
        // Written against `.label` rather than the word it currently holds.
        // What is under test is the COMPOSITION — that the category displaces
        // the performer, that the year lands in brackets, that a repeat gets a
        // number. Spelling the word out as well pins a display string, and in
        // a DEBUG build an assert is not a failing test, it is a dead app: the
        // "Slide Show" rename below shipped without its assert and trapped on
        // every single chapter rip. Three crashes have come from this exact
        // shape. State the rule, never the noun.
        assert(group(.intro, ["Selena Vane"]).outputBaseName(title: "Night Shift 34", year: nil)
               == "\(ChapterCategory.intro.label) - Night Shift 34")
        assert(group(.credits, []).outputBaseName(title: "Night Shift 34", year: 2005)
               == "\(ChapterCategory.credits.label) - Night Shift 34 (2005)")
        assert(group(.bts, ["Sally"]).outputBaseName(title: "X", year: nil)
               == "\(ChapterCategory.bts.label) - X")
        // Two runs of one category can't share a filename.
        assert(group(.bts, []).outputBaseName(title: "X", year: nil, nth: 2)
               == "\(ChapterCategory.bts.label) 2 - X")
        // A scene number is never disambiguated — it already is one.
        assert(group(nil, ["A"], scene: 3).outputBaseName(title: "X", year: nil, nth: 2)
               == "A - X - Scene 3")
        // A title marked Interview cuts into Interviews, not Scenes.
        assert(group(nil, ["A"], scene: 2)
            .outputBaseName(title: "X", year: nil, unit: TitleCategory.interview.unit)
               == "A - X - \(TitleCategory.interview.unit) 2")
        // The unit rule, stated as a rule: .main is the one category whose
        // outputs are not named after it, and every other category names its
        // own. That is the whole contract, and it survives any rename.
        //
        // What used to sit here was `TitleCategory.photos.label == "Slide
        // Show"` — a line that tested nothing except that nobody had touched a
        // word. When somebody did (it was "DVD Photos" before), the app
        // SIGTRAPed on every chapter rip. The rename was correct; the assert
        // was the bug.
        assert(TitleCategory.main.unit != TitleCategory.main.label,
               "the feature's outputs are Scenes, not Mains")
        for category in TitleCategory.allCases where category != .main {
            assert(category.unit == category.label,
                   "only .main gets a special unit; everything else names itself")
        }
        // Menu is the whole title in one piece; photos aren't video at all.
        assert(TitleCategory.menu.isWholeTitle && !TitleCategory.menu.marksScenes)
        assert(TitleCategory.photos.isPhotos && !TitleCategory.photos.marksScenes)
        assert(TitleCategory.interview.marksScenes && TitleCategory.main.marksScenes)
        // A slash would make a subdirectory out of a filename.
        assert(!group(nil, ["A/B"]).outputBaseName(title: "X", year: nil).contains("/"))
    }
}
#endif

@Observable
final class ChapterRipSession: Identifiable {
    let id = UUID()
    let project: DVDProject
    let title: HandBrakeTitle
    /// The disc this title came off. Defaults to the active one — every
    /// screen but the project page's scene shelf is looking at one disc.
    let source: DVDSource?
    /// Where this disc's scene numbering starts. See `sceneOffset`.
    let sceneOffset: Int

    var choicesDisc: RipChoicesStore.Disc? { project.choicesDisc(source) }

    /// Chapters that start a new scene. Chapters BEFORE the first start are
    /// left out entirely (10-second intro chapters, menus) — nothing is
    /// forced anymore.
    var sceneStarts: Set<Int>
    /// Everything from this chapter on is left out (outros/credits). nil = keep to the end.
    var ignoreFrom: Int?
    /// Per-chapter category — intro, outro, or ignore. Absent means ordinary
    /// scene material. Set by right-clicking a chip.
    var chapterCategories: [Int: ChapterCategory] = [:]
    /// What this whole title is. Drives what the outputs are CALLED and
    /// whether chapters get marked at all — see `TitleCategory`.
    ///
    /// No `didSet { saveChoices() }`. It had one, and it crashed the app.
    /// `@Observable` rewrites a stored property into a computed one, so the
    /// assignment in `init` goes through the SETTER — which means `didSet`
    /// fires during initialisation, unlike a plain stored property. Building a
    /// session inside a SwiftUI body therefore wrote rip-choices.json to the
    /// NAS mid-render, which is both an AttributeGraph precondition failure
    /// (state mutated during view update) and one SMB write per title per
    /// redraw. Callers that CHANGE it call `saveChoices()` themselves.
    var titleCategory: TitleCategory = .main

    /// The unified title classification — what this title IS.
    ///
    /// Read from BOTH stores, because neither one can answer alone: the
    /// category says "main" for the feature AND for every bonus scene, and
    /// only the role tells those two apart. Passing `role: nil` here made
    /// `from(role:category:)` fall back on `.scene`, so the main title of
    /// every disc read as Bonus Scene, the picker refused to change it back
    /// (it was already storing "main"), and — since the scene breakdown only
    /// applies to the feature — the performer fields came up blank on the one
    /// title they are meant for.
    var titleKind: TitleKind {
        get {
            TitleKind.from(role: project.scan?.effectiveRoles[title.index]?.role,
                           category: titleCategory.rawValue)
        }
        set {
            let oldCategory = titleCategory
            titleCategory = TitleCategory(rawValue: newValue.categoryValue ?? "main") ?? .main
            if titleCategory != oldCategory {
                saveChoices()
            }
            // The role half, written and PERSISTED. This used to poke
            // `scan.roles` in memory and only when an override already
            // existed — so for a title still carrying its proposal it wrote
            // nothing at all, and even when it did write, the choice was gone
            // as soon as you looked at another project.
            project.persistRole(newValue.role, title: title.index, reason: "chosen by hand")
        }
    }
    /// Per-group performer overrides (one entry per field), keyed by the
    /// group's start chapter.
    var performersByStart: [Int: [String]] = [:]
    /// IAFD data from the project's metadata.md — the scene breakdown drives
    /// per-group naming, the full gendered cast feeds the dropdowns, and the
    /// source URL renders as a link in the Scene Ripper header. Reloadable so
    /// an in-picker IAFD lookup fills everything without reopening.
    private(set) var creditsScenes: [SceneCredit] = []
    private(set) var creditsPerformers: [Performer] = []
    private(set) var creditsURL: String?

    /// First-frame previews per chapter, streamed in by
    /// ChapterThumbnailService. Black frames (fade-ins) mark scene starts.
    var chapterThumbs: [Int: ChapterThumb] = [:]
    var thumbsState: ThumbsState = .idle
    /// Set by the Detect Scenes tile: run the detector as soon as the frames
    /// finish decoding, so the ripper opens with boundaries already marked.
    var autoDetectWhenReady = false
    enum ThumbsState: Equatable { case idle, loading, ready, unavailable(String) }

    /// Chip scrubbing: seconds past each chapter's start (arrow steps) and
    /// the decoded frame per (chapter, offset). Offset 0 = chapterThumbs.
    var scrubOffset: [Int: Int] = [:]
    var scrubFrames: [Int: [Int: ChapterThumb]] = [:]
    var scrubBusy: Set<Int> = []
    /// The chip currently flip-book playing (one at a time; nil = none).
    var playingChapter: Int?

    /// Slideshow-photo extraction (photo-gallery titles): every unique frame
    /// pulled via scene-change detection, user picks which to keep.
    enum SlideshowState: Equatable { case idle, extracting, ready }
    var slideshowState: SlideshowState = .idle
    var slideshowFrames: [URL] = []
    var slideshowSelection: Set<URL> = []

    /// The frame a chip should show right now — the scrubbed one if the user
    /// has stepped forward, else the chapter-start frame.
    func displayedThumb(for chapter: Int) -> ChapterThumb? {
        let offset = scrubOffset[chapter] ?? 0
        guard offset > 0 else { return chapterThumbs[chapter] }
        return scrubFrames[chapter]?[offset] ?? chapterThumbs[chapter]
    }

    init(project: DVDProject, title: HandBrakeTitle, source: DVDSource? = nil) {
        self.project = project
        self.title = title
        let disc = source ?? project.source
        self.source = disc
        self.sceneOffset = Self.sceneOffset(project: project, source: disc)
        let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
        self.creditsScenes = (meta?.scenes ?? []).sorted { $0.number < $1.number }
        self.creditsPerformers = meta?.allPerformers ?? []
        self.creditsURL = meta?.sourceURL
        // Saved choices from a previous visit win over name-based suggestions.
        if let saved = RipChoicesStore.load(folder: project.folderURL,
                                            disc: project.choicesDisc(disc), title: title.index) {
            self.sceneStarts = Set(saved.boundaries)
            self.ignoreFrom = saved.ignoreFrom
            self.titleCategory = saved.titleCategory.flatMap(TitleCategory.init(rawValue:)) ?? .main
            self.chapterCategories = (saved.chapterCategories ?? [:]).reduce(into: [:]) { dict, entry in
                if let chapter = Int(entry.key), let category = ChapterCategory(rawValue: entry.value) {
                    dict[chapter] = category
                }
            }
            self.scrubOffset = (saved.scrubOffsets ?? [:]).reduce(into: [:]) { dict, entry in
                if let chapter = Int(entry.key) { dict[chapter] = entry.value }
            }
            if let lists = saved.performerLists {
                self.performersByStart = lists.reduce(into: [:]) { dict, entry in
                    if let start = Int(entry.key) { dict[start] = entry.value }
                }
            } else {
                // Legacy single-name choices migrate to one-element lists.
                self.performersByStart = saved.performers.reduce(into: [:]) { dict, entry in
                    if let start = Int(entry.key) { dict[start] = [entry.value] }
                }
            }
        } else {
            // Nothing is selected by default — the user sets in/out points by
            // clicking (or auto-detect). Sc_NN chapter names still pre-fill.
            self.sceneStarts = Self.suggestedBoundaries(for: title.chapters)
        }
        #if DEBUG
        _ = Self.selfTest
        TitleKind.selfTest()
        #endif
    }

    /// Back to nothing: no scene starts, no ignore point, no performers.
    /// Saved too, or reopening would bring the old choices straight back.
    func resetChoices() {
        sceneStarts = []
        ignoreFrom = nil
        performersByStart = [:]
        chapterCategories = [:]
        saveChoices()
    }

    /// Persist the current boundaries + performer names for this title so a
    /// revisit shows the same choices.
    func saveChoices() {
        let lists = performersByStart.reduce(into: [String: [String]]()) { dict, entry in
            let names = entry.value.filter { !$0.isEmpty }
            if !names.isEmpty { dict[String(entry.key)] = names }
        }
        RipChoicesStore.save(
            .init(boundaries: sceneStarts.sorted(),
                  performers: lists.compactMapValues(\.first),
                  performerLists: lists,
                  ignoreFrom: ignoreFrom,
                  chapterCategories: chapterCategories.isEmpty ? nil
                      : chapterCategories.reduce(into: [:]) { $0[String($1.key)] = $1.value.rawValue },
                  scrubOffsets: scrubOffset.filter { $0.value > 0 }.isEmpty ? nil
                      : scrubOffset.filter { $0.value > 0 }
                            .reduce(into: [:]) { $0[String($1.key)] = $1.value },
                  titleCategory: titleCategory == .main ? nil : titleCategory.rawValue),
            folder: project.folderURL, disc: choicesDisc, title: title.index
        )
    }

    /// The chapters that start a NUMBERED scene: inside the title, not marked
    /// as something else, not past the ignore point.
    ///
    /// One rule in one place, because two things ask it — `groups`, for the
    /// numbers it hands out, and `sceneOffset`, for the count an later disc
    /// starts after. If those two disagreed, disc 2 would number from a total
    /// that disc 1 never produced.
    static func numberedStarts(boundaries: [Int], chapterCount: Int,
                               categories: [Int: ChapterCategory], ignoreFrom: Int?) -> [Int] {
        boundaries.filter { start in
            guard start >= 1, start <= chapterCount else { return false }
            if let ignoreFrom, start >= ignoreFrom { return false }
            return categories[start] == nil
        }.sorted()
    }

    /// Where this disc's scene numbering starts.
    ///
    /// A two-disc movie is ONE movie. Disc 2 opened at "Scene 1", so its
    /// outputs took the names disc 1's files already had, and the IAFD
    /// breakdown — which numbers scenes across the whole set — lined its
    /// performers up against the wrong scenes. Both discs came out claiming
    /// to be scenes 1-3 by the same women.
    ///
    /// Counts EARLIER DISCS only, never earlier titles. A bonus title's scene
    /// is not scene 7 of the feature, and numbering across titles would
    /// renumber every multi-title project in the library to fix four.
    static func sceneOffset(project: DVDProject, source: DVDSource?) -> Int {
        let ordered = project.sourcesInDiscOrder
        guard ordered.count > 1, let source,
              let mine = ordered.firstIndex(where: { $0.url == source.url }), mine > 0
        else { return 0 }
        let scans = project.knownScans
        return ordered[..<mine].reduce(0) { running, earlier in
            guard let scan = scans[earlier.url] else { return running }
            let disc = project.choicesDisc(earlier)
            let roles = scan.effectiveRoles
            return running + scan.titles.reduce(0) { subtotal, title in
                // Junk is never ripped, so it can never own a scene number —
                // and a 44-second title with one chapter picks up a stray
                // boundary easily enough to push a whole disc out of step.
                guard roles[title.index]?.role != .junk,
                      let choice = RipChoicesStore.load(folder: project.folderURL,
                                                        disc: disc, title: title.index)
                else { return subtotal }
                // A whole-title extra (BTS, interview) is named for what it is,
                // not "Scene N", so it consumes no number. Photos aren't video.
                let category = choice.titleCategory
                    .flatMap(TitleCategory.init(rawValue:)) ?? .main
                guard !category.isWholeTitle, !category.isPhotos else { return subtotal }
                return subtotal + numberedStarts(
                    boundaries: choice.boundaries,
                    chapterCount: title.chapters.count,
                    categories: (choice.chapterCategories ?? [:])
                        .reduce(into: [Int: ChapterCategory]()) { map, entry in
                            if let chapter = Int(entry.key),
                               let value = ChapterCategory(rawValue: entry.value) {
                                map[chapter] = value
                            }
                        },
                    ignoreFrom: choice.ignoreFrom).count
            }
        }
    }

    /// Pre-set scene boundaries from DVD chapter names. Two conventions cover
    /// this library:
    /// - explicit scene markers: "Sc_01", "Scene 2", "sc03" → boundary at each
    /// - per-scene position names: "1-bj", "1-miss", "2-bj" → boundary where
    ///   the leading scene number changes (only used when no explicit markers)
    /// Discs with default "Chapter N" names match neither → no suggestions.
    static func suggestedBoundaries(for chapters: [HandBrakeChapter]) -> Set<Int> {
        var starts: Set<Int> = []
        for ch in chapters {
            guard let name = ch.name?.trimmingCharacters(in: .whitespaces) else { continue }
            if name.range(of: #"^sc(ene)?[_ ]?\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                starts.insert(ch.index)
            }
        }
        if !starts.isEmpty { return starts }

        var lastLeading: Int?
        for ch in chapters {
            guard let name = ch.name,
                  let numRange = name.range(of: #"^\d+"#, options: .regularExpression),
                  let n = Int(name[numRange]) else { continue }
            if let last = lastLeading, n != last {
                starts.insert(ch.index)
            }
            lastLeading = n
        }
        return starts
    }

    #if DEBUG
    /// Runs once per process on first picker open; fails loudly if the
    /// suggester regresses against the two real-world naming conventions.
    private static let selfTest: Void = {
        func chs(_ names: [String]) -> [HandBrakeChapter] {
            var out: [HandBrakeChapter] = []
            for (i, n) in names.enumerated() {
                out.append(HandBrakeChapter(index: i + 1, startTime: 0, duration: 60, name: n))
            }
            return out
        }
        // Tides_Ahoy_6-style: explicit Sc_NN markers win, position names ignored.
        let markers = suggestedBoundaries(for: chs(["Intro", "Sc_01", "1-bj", "1-miss", "Sc_02", "2-bj", "Sc_03", "3-bj"]))
        assert(markers == Set([2, 5, 7]))
        // No explicit markers: boundary where the leading scene number changes.
        let leading = suggestedBoundaries(for: chs(["Intro", "1-bj", "1-cow", "2-bj", "2-pop", "3-bj"]))
        assert(leading == Set([4, 6]))
        // Default names: no suggestions.
        let none = suggestedBoundaries(for: chs(["Chapter 1", "Chapter 2"]))
        assert(none.isEmpty)

        // What counts as a NUMBERED scene. `groups` hands out the numbers and
        // `sceneOffset` counts them; they call this, so they cannot disagree.
        assert(numberedStarts(boundaries: [2, 5, 40], chapterCount: 10,
                              categories: [:], ignoreFrom: nil) == [2, 5],
               "a boundary past the last chapter is not a scene")
        assert(numberedStarts(boundaries: [2, 5], chapterCount: 10,
                              categories: [5: .intro], ignoreFrom: nil) == [2],
               "an intro is still ripped, but it takes no scene number")
        assert(numberedStarts(boundaries: [2, 8], chapterCount: 10,
                              categories: [:], ignoreFrom: 8) == [2],
               "nothing at or past the ignore point is a scene")

        // Two discs in one folder are two records. This is the bug that made
        // disc 2 open on disc 1's boundaries and then save over them.
        let discOne = RipChoicesStore.Disc(name: "Movie (disc 1)", isFirst: true)
        let discTwo = RipChoicesStore.Disc(name: "Movie (disc 2)", isFirst: false)
        assert(RipChoicesStore.storageKey(1, discOne) != RipChoicesStore.storageKey(1, discTwo),
               "the same title on two discs must not share one record")
        assert(RipChoicesStore.storageKey(1, nil) == RipChoicesStore.storageKey(1, nil),
               "a single-disc project keeps the key its file already has")
        assert(!RipChoicesStore.storageKey(1, nil).contains("#"),
               "the unqualified key is what every rip-choices.json on disk uses")

        // Black-frame detection, pinned to a measured real disc (Dunes):
        // 30 s black intro, 2:49 black opening, two sub-second transition
        // cells, five 15-17 min scenes (scene 3 cuts in bright), short
        // mid-action outros between them, 1:37 black credits.
        // Black-ONLY rule: scene 3's bright hard cut (ch 9) is deliberately
        // NOT detected — that's the manual-click case.
        var detect: [HandBrakeChapter] = []
        let durations: [Double] = [30.3, 169.4, 0.4, 4.3, 1072.9, 48.5, 950.7,
                                   28.6, 928.2, 20.4, 1067.7, 44.2, 932.5, 42.0, 97.5]
        for (i, d) in durations.enumerated() {
            detect.append(HandBrakeChapter(index: i + 1, startTime: 0, duration: d, name: nil))
        }
        let yavg: [Int: Double] = [1: 1.0, 2: 1.0, 3: 1.0, 4: 1.0, 5: 1.0, 6: 71.0,
                                   7: 1.0, 8: 99.8, 9: 99.8, 10: 62.8, 11: 1.0,
                                   12: 65.0, 13: 1.0, 14: 77.5, 15: 1.2]
        let result = detectScenes(chapters: detect, yavg: yavg)
        assert(result.starts == Set([2, 5, 7, 11, 13]))
        assert(result.ignoreFrom == 15)
        // All-bright long chapters (the user's false-positive disc): nothing.
        var bright: [HandBrakeChapter] = []
        for i in 1...6 {
            bright.append(HandBrakeChapter(index: i, startTime: 0, duration: 900, name: nil))
        }
        let brightYavg = Dictionary(uniqueKeysWithValues: (1...6).map { ($0, 80.0) })
        assert(detectScenes(chapters: bright, yavg: brightYavg).starts.isEmpty)

        // Per-disc black floor, from three real caches. A flat 26 threshold
        // found NOTHING on the first two — their black frames read ~32 and
        // ~53 — which is the "auto-detect does nothing" bug.
        assert(blackThreshold([32.4, 32.4, 32.4, 65.7, 77.6, 88.6, 114.5]) == 32.4)
        assert(blackThreshold([16, 31.9, 34.1, 43.3, 52.7, 53.2, 79.3, 103.9]) == 53.2)
        assert(blackThreshold([1.0, 1.0, 1.2, 62.8, 71.0, 99.8]) == blackLevel)
        // No dark cluster at all → the floor, i.e. detect nothing.
        assert(blackThreshold([80.0, 80.0, 80.0, 81.0]) == blackLevel)

        // Intro detection, from the disc that prompted it: 2m17s in front of
        // 33-minute scenes. Chapters 1-2 are the trailer, 3+ are the film.
        var introDisc: [HandBrakeChapter] = []
        for (i, d) in [70.0, 67.0, 1980.0, 1900.0, 2100.0].enumerated() {
            introDisc.append(HandBrakeChapter(index: i + 1, startTime: 0, duration: d, name: nil))
        }
        let intro = detectIntro(chapters: introDisc, starts: Set([1, 3, 4, 5]))
        assert(intro[1] == .intro && intro[2] == .intro, "the whole leading run is the intro")
        assert(intro[3] == nil, "the film itself is not")

        // A disc whose scenes really ARE short keeps its first one: the test
        // is relative to the disc, not an absolute duration.
        var shortDisc: [HandBrakeChapter] = []
        for i in 1...4 {
            shortDisc.append(HandBrakeChapter(index: i, startTime: 0, duration: 300, name: nil))
        }
        assert(detectIntro(chapters: shortDisc, starts: Set([1, 2, 3, 4])).isEmpty)
        // Too few scenes to have an opinion — two starts prove nothing.
        assert(detectIntro(chapters: introDisc, starts: Set([1, 3])).isEmpty)
    }()
    #endif

    var defaultPerformer: String { project.performers.first ?? "" }

    // MARK: - Black-frame scene detection

    /// Thresholds tuned on a real disc (15–17 min scene chapters fading in
    /// from black, 20–48 s mid-action outro chapters, 30 s intro, 1:37
    /// credits). ponytail: constants, not settings — revisit only if a disc
    /// family disagrees.
    static let blackLevel = 26.0         // first-frame YAVG at/below = always black
    static let blackCeiling = 60.0       // nothing brighter than this is a fade-in
    static let blackSeparation = 20.0    // gap that makes a dark cluster real
    static let minStartLength = 60.0     // shorter chapters never start a scene
    static let creditsMaxLength = 120.0  // trailing short black chapters = credits

    var canAutoDetect: Bool { thumbsState == .ready && !chapterThumbs.isEmpty }

    /// Apply black-frame detection to this session's starts + ignore point.
    /// Returns false when the frames hold no fade-ins — the caller says so
    /// rather than leaving a button that looks broken.
    @discardableResult
    func autoDetectScenes() -> Bool {
        let yavg = chapterThumbs.mapValues(\.yavg)
        let detected = Self.detectScenes(chapters: title.chapters, yavg: yavg)
        guard !detected.starts.isEmpty else { return false }
        sceneStarts = detected.starts
        ignoreFrom = detected.ignoreFrom
        chapterCategories = Self.detectIntro(chapters: title.chapters, starts: detected.starts)
        saveChoices()
        return true
    }

    /// A leading run that is far too short to be a scene is the studio trailer.
    ///
    /// Measured on the disc that prompted this: 2m17s of intro in front of a
    /// 33-minute scene. Detection can't tell the two apart by blackness — both
    /// fade in — so it goes by SIZE relative to the film's own scenes: the
    /// first scene start is the intro only when it is under a quarter of the
    /// median of the rest. A disc whose scenes really are all short therefore
    /// never loses its first one, because the comparison moves with the disc.
    ///
    /// It marks the chapter as Intro rather than dropping it: an intro is
    /// content, it just isn't Scene 1.
    static func detectIntro(chapters: [HandBrakeChapter],
                            starts: Set<Int>) -> [Int: ChapterCategory] {
        let ordered = starts.sorted()
        guard ordered.count >= 3 else { return [:] }
        func span(from start: Int, to next: Int?) -> Double {
            let end = (next ?? (chapters.count + 1)) - 1
            return chapters.filter { (start...end).contains($0.index) }
                .reduce(0.0) { $0 + $1.duration }
        }
        let spans = ordered.enumerated().map { i, start in
            span(from: start, to: i + 1 < ordered.count ? ordered[i + 1] : nil)
        }
        let rest = spans.dropFirst().sorted()
        guard let median = rest.isEmpty ? nil : rest[rest.count / 2], median > 0 else { return [:] }
        guard spans[0] < median * 0.25 else { return [:] }
        // Every chapter from the first start up to the second one is the intro.
        let end = ordered[1] - 1
        return Dictionary(uniqueKeysWithValues:
            chapters.map(\.index).filter { $0 >= ordered[0] && $0 <= end }.map { ($0, .intro) })
    }

    /// What counts as black ON THIS DISC. Encoders disagree about the black
    /// floor — measured across this library, fade-in frames read YAVG ~1 on
    /// some discs, 16 on most, 32 on others, and a flat 26 threshold silently
    /// found nothing on the last group. The frames themselves say where the
    /// line is: sort them and the widest gap below `blackCeiling` splits the
    /// fade-ins from the content (the two clusters are 30+ apart in practice).
    /// No such gap — an all-bright disc with no fades at all — falls back to
    /// the absolute floor, so "nothing detected" stays the answer there.
    static func blackThreshold(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard sorted.count > 2 else { return blackLevel }
        var widest = (gap: 0.0, low: 0.0)
        for i in 0..<(sorted.count - 1) where sorted[i] <= blackCeiling {
            let gap = sorted[i + 1] - sorted[i]
            if gap > widest.gap { widest = (gap, sorted[i]) }
        }
        return widest.gap >= blackSeparation ? max(widest.low, blackLevel) : blackLevel
    }

    /// Scene starts from the decoded first frames: ONLY chapters whose first
    /// frame is mostly black (the fade-in) and that run scene-worthy length.
    /// Duration alone never starts a scene — a long chapter that opens bright
    /// is mid-action, and marking it is exactly the false positive the user
    /// hit. A scene that hard-cuts in bright is the manual-click case. Short
    /// leading chapters (intros) fall out naturally; a trailing run of short
    /// black-starting chapters is the credits → ignore point. Short mid-title
    /// chapters (scene outros) stay members of their scene.
    static func detectScenes(chapters: [HandBrakeChapter],
                             yavg: [Int: Double]) -> (starts: Set<Int>, ignoreFrom: Int?) {
        let threshold = blackThreshold(Array(yavg.values))
        func isBlack(_ index: Int) -> Bool {
            guard let value = yavg[index] else { return false }
            return value <= threshold
        }
        var starts: Set<Int> = []
        for chapter in chapters {
            if isBlack(chapter.index) && chapter.duration >= minStartLength {
                starts.insert(chapter.index)
            }
        }
        var ignore: Int?
        for chapter in chapters.reversed() {
            if chapter.duration <= creditsMaxLength && isBlack(chapter.index) {
                ignore = chapter.index
            } else {
                break
            }
        }
        if let ignore { starts = starts.filter { $0 < ignore } }
        return (starts, ignore)
    }

    /// Re-read the IAFD data from the project's metadata.md — called after an
    /// in-picker IAFD lookup lands.
    func reloadCreditsScenes() {
        let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
        creditsScenes = (meta?.scenes ?? []).sorted { $0.number < $1.number }
        creditsPerformers = meta?.allPerformers ?? []
        creditsURL = meta?.sourceURL
    }

    // MARK: - Performer fields (Scene Ripper)

    /// Manual entry snaps to a known name when it matches case-insensitively —
    /// typing "mandy bright" lands the canonical "Mandy Bright".
    func canonicalName(_ typed: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return typed }
        var known = creditsPerformers.map(\.name)
        known += creditsScenes.map(\.femalePerformer)
        known += project.performers
        return known.first {
            $0.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        } ?? typed
    }

    /// Set one performer field of a group. `current` is the group's resolved
    /// list (suggestions included) so the first edit seeds the override.
    func setPerformer(_ name: String, forStart start: Int, slot: Int, current: [String]) {
        var list = performersByStart[start] ?? current
        while list.count <= slot { list.append("") }
        list[slot] = canonicalName(name)
        performersByStart[start] = list
        saveChoices()
    }

    /// Add an empty performer field to a group (the + button).
    func addPerformerSlot(forStart start: Int, current: [String]) {
        performersByStart[start] = (performersByStart[start] ?? current) + [""]
        saveChoices()
    }

    /// The IAFD scene number a group maps to, read from its start chapter's
    /// name ("Sc_03" → 3). Discs usually run Intro, Scene 1…N, outro — the
    /// Sc markers are the reliable anchor, not the group's position.
    func creditsSceneNumber(forStart start: Int) -> Int? {
        guard var name = title.chapters.first(where: { $0.index == start })?.name?.lowercased()
        else { return nil }
        guard name.hasPrefix("sc") else { return nil }
        name = String(name.dropFirst(name.hasPrefix("scene") ? 5 : 2))
            .trimmingCharacters(in: CharacterSet(charactersIn: "_ -"))
        let digits = name.prefix(while: \.isNumber)
        return Int(digits)
    }

    /// Does the scene breakdown describe THIS title?
    ///
    /// Only the main title. "Scene 3 is Amalia Joly" is a fact about the
    /// feature and about nothing else on the disc — a bonus scene, a BTS reel
    /// and an interview each have their own cast, which no source lists. Auto-
    /// filling the feature's names into them invents a credit and then writes
    /// it into a filename, where it looks exactly like a fact somebody checked.
    /// Every other kind starts blank for a person to fill in; the breakdown
    /// card stays on screen, so filling it in is still one click.
    static func breakdownApplies(to kind: TitleKind) -> Bool { kind == .feature }

    /// Suggested performer for a group: the matching IAFD scene's woman.
    func suggestedPerformer(forStart start: Int) -> String? {
        suggestedPerformers(forStart: start)?.first
    }

    /// Everyone the breakdown credits to that scene — a scene routinely has
    /// two or three women in it, and pinning only the lead left the others
    /// credited to no scene at all.
    func suggestedPerformers(forStart start: Int) -> [String]? {
        guard let number = creditsSceneNumber(forStart: start),
              let scene = creditsScenes.first(where: { $0.number == number })
        else { return nil }
        return Self.cast(of: scene)
    }

    /// A breakdown row's women, lead first. `performers` is the full list when
    /// the page gave one; older records only ever stored the lead, so they
    /// fall back to it rather than reading as an empty scene.
    static func cast(of scene: SceneCredit) -> [String]? {
        if let all = scene.performers, !all.isEmpty { return all }
        return scene.femalePerformer.isEmpty ? nil : [scene.femalePerformer]
    }

    /// Fallback when chapter names carry no Sc_NN anchor: the i-th group maps
    /// to the i-th IAFD scene — counting from where this DISC starts, since
    /// the breakdown numbers scenes across the whole set and disc 2's first
    /// scene is not the movie's first.
    // DEAD: unreferenced — flagged by tools/find-dead-code.py, remove before shipping.
    private func positionalPerformer(index: Int) -> String? {
        positionalPerformers(index: index)?.first
    }

    /// The positional fallback's whole cast, for the same reason as
    /// `suggestedPerformers`.
    private func positionalPerformers(index: Int) -> [String]? {
        let nth = index + sceneOffset
        guard nth < creditsScenes.count else { return nil }
        return Self.cast(of: creditsScenes[nth])
    }

    func toggleBoundary(at chapter: Int) {
        if sceneStarts.contains(chapter) {
            sceneStarts.remove(chapter)
        } else {
            sceneStarts.insert(chapter)
        }
        saveChoices()
    }

    /// The last chapter that participates in any scene.
    var lastIncludedChapter: Int {
        let count = title.chapters.count
        guard let ignoreFrom else { return count }
        return min(max(ignoreFrom - 1, 0), count)
    }

    /// Every chapter marked ignore — excluded from every group and shown
    /// ghosted so a dropped chapter is VISIBLE rather than simply absent.
    /// Includes the tail cut off by `ignoreFrom`, so the two mechanisms show
    /// up in one place instead of behaving differently.
    var ignoredChapters: [Int] {
        let tail = ignoreFrom.map { from in
            title.chapters.map(\.index).filter { $0 >= from }
        } ?? []
        let marked = chapterCategories.filter { $0.value == .ignore }.map(\.key)
        return Set(tail + marked).sorted()
    }

    func category(of chapter: Int) -> ChapterCategory? {
        if let explicit = chapterCategories[chapter] { return explicit }
        if let ignoreFrom, chapter >= ignoreFrom { return .ignore }
        return nil
    }

    /// The scene groups, plus the named Intro/Outro bookends.
    ///
    /// A scene's range stops at any ignored chapter inside it rather than
    /// swallowing it: a `-c copy` cut is one contiguous span, so including a
    /// chapter marked garbage would put the garbage in the scene. The scene
    /// keeps the part before it; the part after starts a new scene only if the
    /// user marked one there, which is the honest reading of "ignore this".
    var groups: [ChapterGroup] {
        let ignored = Set(ignoredChapters)
        let chapterCount = title.chapters.count
        guard chapterCount > 0 else { return [] }

        // A menu loop has no scenes to find and a photo gallery isn't video —
        // neither is improved by asking someone to mark chapters in it.
        if titleCategory.isPhotos { return [] }
        if titleCategory.isWholeTitle {
            return [ChapterGroup(sceneNumber: 1, range: 1...chapterCount,
                                 duration: title.duration,
                                 performers: performersByStart[1] ?? [""],
                                 category: nil)]
        }

        func duration(_ range: ClosedRange<Int>) -> Double {
            title.chapters.filter { range.contains($0.index) && !ignored.contains($0.index) }
                .reduce(0.0) { $0 + $1.duration }
        }
        /// Contiguous runs of chapters carrying the same category.
        func runs(of category: ChapterCategory) -> [ClosedRange<Int>] {
            let marked = chapterCategories.filter { $0.value == category }.keys.sorted()
            var out: [ClosedRange<Int>] = []
            for chapter in marked {
                if let last = out.last, last.upperBound + 1 == chapter {
                    out[out.count - 1] = last.lowerBound...chapter
                } else {
                    out.append(chapter...chapter)
                }
            }
            return out
        }

        // Scenes, from the starts the user set, trimmed at anything ignored.
        let starts = Self.numberedStarts(boundaries: Array(sceneStarts),
                                         chapterCount: chapterCount,
                                         categories: chapterCategories,
                                         ignoreFrom: ignoreFrom)
        var scenes: [ChapterGroup] = []
        for (i, start) in starts.enumerated() {
            let hardEnd = i + 1 < starts.count ? starts[i + 1] - 1 : chapterCount
            // Stop before the first chapter that isn't this scene's material.
            var end = start
            while end + 1 <= hardEnd, category(of: end + 1) == nil { end += 1 }
            // Every woman the breakdown credits to this scene, not just the
            // lead — the Ripper draws one field per name, so a three-hander
            // arrives with three fields filled instead of two blanks nobody
            // knows to go looking for.
            let auto: [String] = Self.breakdownApplies(to: titleKind)
                ? (suggestedPerformers(forStart: start)
                    ?? positionalPerformers(index: i)
                    ?? [defaultPerformer])
                : [""]
            scenes.append(ChapterGroup(sceneNumber: sceneOffset + scenes.count + 1,
                                       range: start...end,
                                       duration: duration(start...end),
                                       performers: performersByStart[start]
                                           ?? (auto.isEmpty ? [""] : auto),
                                       category: nil))
        }

        // Everything that is content but not a numbered scene: named, ripped,
        // and kept out of the scene numbering.
        let extras = ChapterCategory.offered.filter(\.isRipped).flatMap { category in
            runs(of: category).map { range in
                ChapterGroup(sceneNumber: 0, range: range, duration: duration(range),
                             performers: performersByStart[range.lowerBound] ?? [""],
                             category: category)
            }
        }
        return (scenes + extras).sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Just the numbered scenes — what the IAFD breakdown lines up against.
    var sceneGroups: [ChapterGroup] { groups.filter { $0.category == nil } }

    /// Set (or clear) what a chapter is. Clearing a chapter that the legacy
    /// `ignoreFrom` covers has to move that cut point too, or the chapter
    /// stays ignored and the click appears to do nothing.
    func setCategory(_ category: ChapterCategory?, for chapter: Int) {
        if let category {
            chapterCategories[chapter] = category
            // A chapter can't both start a scene and be a bookend.
            if category != .ignore || sceneStarts.contains(chapter) {
                sceneStarts.remove(chapter)
            }
        } else {
            chapterCategories[chapter] = nil
            if let from = ignoreFrom, chapter >= from {
                // It was covered by the tail cut — move the cut past it.
                ignoreFrom = chapter + 1 <= title.chapters.count ? chapter + 1 : nil
            }
        }
        saveChoices()
    }
}
