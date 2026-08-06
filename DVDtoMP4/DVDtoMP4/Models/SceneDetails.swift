import Foundation

// What the app knows about ONE scene, beyond what its filename says.
//
// A folder full of `.mkv` and `.mp4` can't tell you which files are the film's
// scenes, which are a behind-the-scenes reel, or which one is worth coming
// back to. That is a judgement about the CONTENT, so it lives with the project
// (ADR 0001) in `Metadata/scenes.json` and travels with the folder.
//
// Keyed by FILENAME, not path: a scene that moves from `Exported/` to
// `Scenes/`, or a whole project that moves to another machine, keeps what was
// said about it. The trade is that two files with the same name in different
// folders share a record — which in this layout means the master and its MP4,
// and those SHOULD share one.

/// Scene or featurette — the distinction the filename can't carry.
enum SceneKind: String, Codable, CaseIterable {
    /// A numbered scene of the film itself.
    case scene
    /// Behind-the-scenes, an interview, a trailer — real content, not a scene.
    case featurette
    /// Anything else worth keeping but not worth counting.
    case other

    var label: String {
        switch self {
        case .scene: "Scene"
        case .featurette: "Featurette"
        case .other: "Other"
        }
    }

    var symbol: String {
        switch self {
        case .scene: "film"
        case .featurette: "sparkles.tv"
        case .other: "square.stack"
        }
    }

    /// The app's guess from the filename. A scene number makes it a Scene;
    /// the words the library actually uses make it a Featurette.
    static func propose(filename: String) -> SceneKind {
        let lower = filename.lowercased()
        // Intro/outro/credits/menu are here because the ripper NAMES its
        // outputs with them ("Intro - Harbour 2 - 480p"), so leaving them
        // out meant the app's own filenames proposed "Other".
        for marker in ["bts", "behind the scenes", "behind-the-scenes", "trailer",
                       "interview", "featurette", "bonus", "extra", "photo", "slideshow",
                       "intro", "outro", "credits", "menu"]
        where lower.contains(marker) {
            return .featurette
        }
        return SceneRename.sceneNumber(from: filename) != nil ? .scene : .other
    }
}

/// How much to cut off each edge, in SOURCE pixels.
///
/// Pixels, not a fraction, because that is the unit both tools downstream
/// speak: HandBrake's `--crop top:bottom:left:right` and ffmpeg's
/// `crop=w:h:x:y` are both integer pixel geometry, and a fraction would
/// re-introduce rounding at exactly the place where being one pixel out shows
/// as a black line along the edge of every frame.
struct SceneCrop: Codable, Equatable {
    var top: Int = 0
    var bottom: Int = 0
    var left: Int = 0
    var right: Int = 0

    var isEmpty: Bool { top == 0 && bottom == 0 && left == 0 && right == 0 }

    /// HandBrake wants even numbers — an odd crop on chroma-subsampled video
    /// is rejected outright, which would fail the encode rather than the
    /// slider. Rounded DOWN so a nudge never eats a pixel of picture.
    var evened: SceneCrop {
        SceneCrop(top: top - top % 2, bottom: bottom - bottom % 2,
                  left: left - left % 2, right: right - right % 2)
    }

    /// `--crop top:bottom:left:right`, or nil when there is nothing to cut.
    var handBrakeArgument: String? {
        let c = evened
        guard !c.isEmpty else { return nil }
        return "\(c.top):\(c.bottom):\(c.left):\(c.right)"
    }

    /// `crop=w:h:x:y` for ffmpeg, given the source size.
    func ffmpegFilter(width: Int, height: Int) -> String? {
        let c = evened
        guard !c.isEmpty else { return nil }
        let w = width - c.left - c.right
        let h = height - c.top - c.bottom
        guard w > 15, h > 15 else { return nil }
        return "crop=\(w):\(h):\(c.left):\(c.top)"
    }

    /// Is this crop physically possible on a frame of this size? A crop saved
    /// against one resolution and applied to another would otherwise ask for a
    /// negative picture.
    func fits(width: Int, height: Int) -> Bool {
        left + right < width - 15 && top + bottom < height - 15
            && top >= 0 && bottom >= 0 && left >= 0 && right >= 0
    }
}

struct SceneRecord: Codable, Equatable {
    /// Filename including extension — the key.
    var file: String
    var kind: SceneKind
    var favourite: Bool = false
    /// Set by a person; the proposal never overrides it (same rule as Roles).
    var kindByHand: Bool = false
    var note: String = ""
    /// Black bars to cut, in source pixels. Absent means the whole frame —
    /// which is what every record written before cropping existed means too.
    var crop: SceneCrop?
    /// The frame size the crop was measured against, so applying it to a
    /// differently-sized source can be refused rather than guessed at.
    var cropWidth: Int?
    var cropHeight: Int?
}

/// `Metadata/scenes.json` — every scene record for one project.
enum SceneStore {
    private static let lock = NSLock()
    private static var cache: [URL: [String: SceneRecord]] = [:]

    static func all(project: URL) -> [String: SceneRecord] {
        lock.lock()
        if let hit = cache[project] { lock.unlock(); return hit }
        lock.unlock()
        let loaded = read(project: project)
        lock.lock(); cache[project] = loaded; lock.unlock()
        return loaded
    }

    private static func read(project: URL) -> [String: SceneRecord] {
        guard let data = try? Data(contentsOf: ProjectLayout.sceneFile(of: project)),
              let list = try? JSONDecoder().decode([SceneRecord].self, from: data)
        else { return [:] }
        return Dictionary(list.map { ($0.file, $0) }, uniquingKeysWith: { _, last in last })
    }

    /// This scene's record — stored, or the app's proposal if nothing is saved.
    static func record(project: URL, file: URL) -> SceneRecord {
        let name = file.lastPathComponent
        if let stored = all(project: project)[name] { return stored }
        return SceneRecord(file: name, kind: SceneKind.propose(filename: name))
    }

    @discardableResult
    static func save(_ record: SceneRecord, project: URL) -> Bool {
        var records = all(project: project)
        records[record.file] = record
        lock.lock(); cache[project] = records; lock.unlock()
        ProjectLayout.ensureFolders(of: project)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records.values.sorted { $0.file < $1.file }) else {
            return false
        }
        return (try? data.write(to: ProjectLayout.sceneFile(of: project), options: .atomic)) != nil
    }

    static func invalidate(_ project: URL) {
        lock.lock(); cache[project] = nil; lock.unlock()
    }

    /// Favourites in this project, by filename.
    static func favourites(project: URL) -> Set<String> {
        Set(all(project: project).values.filter(\.favourite).map(\.file))
    }

    /// The key for a scene that exists only as chapter marks on the disc.
    ///
    /// A record is keyed by FILENAME, and an unripped scene has none. That is
    /// exactly why the heart on one did nothing: the details sheet loaded no
    /// record, and the toggle's `guard let record` returned in silence, so the
    /// button rendered, clicked, and changed nothing.
    ///
    /// ponytail: the key changes the moment the scene is ripped, so a
    /// favourite marked before the rip does not follow the file out. Carrying
    /// it across belongs in `runChapterRip`, which is the only place that
    /// knows both names at once.
    static func discKey(titleIndex: Int, chapters: ClosedRange<Int>) -> String {
        String(format: "disc-t%02d-c%02d-%02d", titleIndex, chapters.lowerBound, chapters.upperBound)
    }

    static func discRecord(project: URL, titleIndex: Int,
                           chapters: ClosedRange<Int>) -> SceneRecord {
        let key = discKey(titleIndex: titleIndex, chapters: chapters)
        if let stored = all(project: project)[key] { return stored }
        return SceneRecord(file: key, kind: .scene)
    }
}

#if DEBUG
extension SceneKind {
    static let selfTest: Void = {
        // The library's own naming, not invented examples.
        assert(propose(filename: "Rolling Thunder 5 - Scene 1.mp4") == .scene)
        assert(propose(filename: "Title - Sc_04, 29.97fps, 480p.mkv") == .scene)
        assert(propose(filename: "Rolling Thunder 5 - Marlee Danes - BTS.mp4") == .featurette)
        assert(propose(filename: "All About Eva - Trailer.mp4") == .featurette)
        assert(propose(filename: "Photo Slideshow.mkv") == .featurette)
        assert(propose(filename: "ALL_ABOUT_EVA_ANGELINA-C1_t01.mkv") == .other,
               "a raw rip name claims nothing")
        // A featurette that happens to carry a number is still a featurette:
        // the marker wins, because "Scene 2" in a BTS filename means the scene
        // it is ABOUT.
        assert(propose(filename: "Title - Scene 2 BTS.mp4") == .featurette)
        // The ripper's own bookend names. These come out of this app, so
        // failing to recognise them meant it couldn't read its own filenames.
        assert(propose(filename: "Intro - Harbour 2 - 480p.mp4") == .featurette)
        assert(propose(filename: "Credits - Harbour 2 - 480p.mp4") == .featurette)
    }()
}
#endif
