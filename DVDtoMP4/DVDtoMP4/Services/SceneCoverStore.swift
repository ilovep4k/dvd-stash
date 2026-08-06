import Foundation

/// The frame a person PICKED to represent a scene.
///
/// It lives with the project, not in the frame caches, because it is a
/// decision and not a decode. `ChapterThumbnailService` and `SceneFrameService`
/// are disposable accelerators (ADR 0001) — a cache-version bump wipes the
/// whole directory, a rescan re-derives it, another Mac has never seen it —
/// and none of that is allowed to lose somebody's choice of cover. Same
/// reasoning that keeps rip-choices.json and Metadata/scan-*.json in the
/// folder: the expensive thing is the human decision, not the bytes.
///
/// Keyed by the scene's POSITION — disc, title, first chapter — which is
/// `SavedScene.id`. Not by name: renaming the performer or re-deriving the
/// filename from a new IAFD breakdown must not orphan the cover.
enum SceneCoverStore {
    /// Beside `Metadata/scan-*.json` and `Metadata/Assets`, which is where
    /// this project layout already keeps things that describe a disc rather
    /// than being one.
    static func folder(project: URL) -> URL {
        project.appendingPathComponent("Metadata/Scene Covers", isDirectory: true)
    }

    static func url(project: URL, sceneID: String) -> URL {
        folder(project: project).appendingPathComponent("\(safe(sceneID)).jpg")
    }

    static func cover(project: URL, sceneID: String) -> URL? {
        let file = url(project: project, sceneID: sceneID)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Copy `frame` in as this scene's cover, replacing any previous choice.
    /// Returns the stored copy — the caller should show THAT, so what is on
    /// screen is the file that will still be there next launch.
    @discardableResult
    static func set(_ frame: URL, project: URL, sceneID: String) -> URL? {
        let dest = url(project: project, sceneID: sceneID)
        do {
            try FileManager.default.createDirectory(at: folder(project: project),
                                                    withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: frame, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static func clear(project: URL, sceneID: String) {
        try? FileManager.default.removeItem(at: url(project: project, sceneID: sceneID))
    }

    /// The id is machine-made ("disc#3-17"), so this only has to survive that
    /// shape — not arbitrary user text. A disc name is the one part a person
    /// chose, and it reaches here through the folder name.
    private static func safe(_ id: String) -> String {
        String(id.map { "/:\\".contains($0) ? "-" : $0 })
    }
}

#if DEBUG
extension SceneCoverStore {
    /// Two scenes on two discs of the same set both sit at title 1 chapter 2.
    /// If the key collapsed them, picking a cover for one would silently
    /// repoint the other — assert the RELATIONSHIP, not the spelling.
    static let selfTest: Void = {
        let project = URL(fileURLWithPath: "/tmp/p")
        let discOne = url(project: project, sceneID: "DISC_ONE#1-2")
        let discTwo = url(project: project, sceneID: "DISC_TWO#1-2")
        assert(discOne != discTwo, "two discs' scene 1 must not share a cover file")

        let slashed = url(project: project, sceneID: "A/B#1-2")
        assert(slashed.deletingLastPathComponent() == folder(project: project),
               "a disc name with a slash must not escape the covers folder")
    }()
}
#endif
