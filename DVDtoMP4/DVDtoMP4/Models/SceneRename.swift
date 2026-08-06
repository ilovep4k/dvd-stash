import Foundation

// Renaming already-exported scene files to the library convention by matching
// the scene number in their filename to the IAFD scene breakdown.
//
// The library is full of hand-made exports — "Rolling Thunder 5 - Scene 3
// Marlee.mp4" in an "Exported Scenes" folder — that predate the naming
// convention. The scene NUMBER is the join key: whatever else the filename
// says, "Scene 3" means IAFD scene 3, which names the performer.

struct SceneRenamePlan: Identifiable {
    let url: URL
    let sceneNumber: Int
    let performer: String
    let newName: String
    var enabled = true

    var id: URL { url }
    var currentName: String { url.lastPathComponent }
}

enum SceneRename {
    /// Scene number from a filename. Requires the word "scene"/"sc" so a
    /// series number in the title can't be mistaken for one — "Bangin N' Da
    /// Hood 5 - Scene 1.mp4" is scene 1, not scene 5. A trailing "Scene 2 of
    /// 5" style range keeps the first number.
    static func sceneNumber(from filename: String) -> Int? {
        let stem = (filename as NSString).deletingPathExtension
        let patterns = [#"(?i)\bscene\s*[_\-–]?\s*(\d{1,2})\b"#, #"(?i)\bsc[_\-]?(\d{1,2})\b"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(stem.startIndex..., in: stem)
            if let match = regex.firstMatch(in: stem, range: range),
               let digits = Range(match.range(at: 1), in: stem),
               let number = Int(stem[digits]) {
                return number
            }
        }
        return nil
    }

    /// "{title} ({year}) - {performer} - Scene N, {fps}fps, {res}p.{ext}" —
    /// the same convention the rip pipelines write. Empty parts drop out.
    static func newName(title: String, year: Int?, performer: String, scene: Int,
                        suffix: String, ext: String) -> String {
        var name = title
        if let year { name += " (\(year))" }
        if !performer.isEmpty { name += " - \(performer)" }
        name += " - Scene \(scene)\(suffix)"
        // "/" and ":" are illegal in a filename; ":" also shows as "/" in Finder.
        name = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: " -")
        return ext.isEmpty ? name : "\(name).\(ext)"
    }

    #if DEBUG
    static let selfTest: Void = {
        // The real library case: the title's own "5" must not win.
        assert(sceneNumber(from: "Rolling Thunder 5 - Scene 1.mp4") == 1)
        assert(sceneNumber(from: "Rolling Thunder 5 - Scene 3 Marlee.mp4") == 3)
        assert(sceneNumber(from: "Title - Sc_04, 29.97fps, 480p.mkv") == 4)
        assert(sceneNumber(from: "Rolling Thunder 5 - Marlee Danes - BTS.mp4") == nil)
        assert(sceneNumber(from: "Banging Marlee QTGMC.mp4") == nil)
        assert(newName(title: "Rolling Thunder 5", year: 2007, performer: "Marlee Danes",
                       scene: 3, suffix: ", 29.97fps, 480p", ext: "mp4")
               == "Rolling Thunder 5 (2007) - Marlee Danes - Scene 3, 29.97fps, 480p.mp4")
        // No year / no performer still produces a legal name.
        assert(newName(title: "X", year: nil, performer: "", scene: 1, suffix: "", ext: "mkv")
               == "X - Scene 1.mkv")
    }()
    #endif
}
