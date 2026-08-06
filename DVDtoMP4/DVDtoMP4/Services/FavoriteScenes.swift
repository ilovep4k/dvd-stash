import Foundation

// Every favourite scene in the library, gathered from all of it.
//
// Two ways a scene becomes a favourite, and only one of them is a click:
//
//   Explicit — somebody hit the heart. Stored in that project's scenes.json.
//
//   By cast — a favourite performer is in it. DERIVED, never written. Writing
//   it would mean touching every project's scenes.json the first time somebody
//   stars a name, and then having no way to un-star it without touching them
//   all again. Derived, the rule stays true in both directions for free: add a
//   favourite and their scenes appear, remove them and they go.
//
// The cast test reads the FILENAME, which is not a shortcut — the library's
// naming convention puts the performer in it (`{title} ({year}) - {performer} -
// Scene N, {res}p.mkv`), and filenames come back with the library scan, so the
// whole sweep costs nothing. The breakdown in metadata.md would be a per-
// project read of a file most projects don't have.
enum FavoriteScenes {

    struct Item: Identifiable, Equatable {
        let projectTitle: String
        let projectFolder: URL
        let file: URL
        /// True when somebody clicked the heart, as opposed to being here
        /// because of who is in it.
        let starred: Bool
        /// The favourite performer that put it here, when that is why.
        let via: String?

        var id: String { file.path }
        var name: String { file.deletingPathExtension().lastPathComponent }
    }

    /// Does this filename credit `favorite`?
    ///
    /// Delimited, not `contains`. A bare substring test makes "Ali" match
    /// Alice and Natalia, and a library this size will have both.
    static func credits(_ filename: String, favorite: String) -> Bool {
        let stem = (filename as NSString).deletingPathExtension.lowercased()
        let needle = favorite.lowercased().trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty, !stem.isEmpty else { return false }
        var from = stem.startIndex
        while let found = stem.range(of: needle, range: from..<stem.endIndex) {
            let beforeOK = found.lowerBound == stem.startIndex
                || !stem[stem.index(before: found.lowerBound)].isLetter
            let afterOK = found.upperBound == stem.endIndex
                || !stem[found.upperBound].isLetter
            if beforeOK && afterOK { return true }
            guard found.upperBound < stem.endIndex else { break }
            from = stem.index(after: found.lowerBound)
        }
        return false
    }

    /// Which favourite name a scene credits, if any.
    static func creditedFavorite(_ filename: String, favorites: [String]) -> String? {
        favorites.first { credits(filename, favorite: $0) }
    }

    /// Every favourite scene across the given projects.
    ///
    /// `starredLookup` is injected so this stays testable and so the caller
    /// decides how expensive the per-project read is — in the app it is
    /// `SceneStore.favourites`, which caches.
    static func gather(projects: [DVDProject],
                       favorites: [String],
                       starredLookup: (URL) -> Set<String>) -> [Item] {
        var out: [Item] = []
        for project in projects {
            let files = project.sceneFiles
            guard !files.isEmpty else { continue }
            let starred = starredLookup(project.folderURL)
            for file in files {
                let name = file.lastPathComponent
                let isStarred = starred.contains(name)
                let via = isStarred ? nil : creditedFavorite(name, favorites: favorites)
                guard isStarred || via != nil else { continue }
                out.append(Item(projectTitle: project.title,
                                projectFolder: project.folderURL,
                                file: file, starred: isStarred, via: via))
            }
        }
        // Newest-looking first is a lie without mtimes we haven't read, so the
        // order is the library's: by film, then by scene within it.
        return out.sorted {
            $0.projectTitle == $1.projectTitle
                ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : $0.projectTitle.localizedStandardCompare($1.projectTitle) == .orderedAscending
        }
    }

    /// Scenes per page in the browser.
    static let pageSize = 30

    static func page(_ items: [Item], index: Int) -> [Item] {
        let start = max(0, index) * pageSize
        guard start < items.count else { return [] }
        return Array(items[start..<min(start + pageSize, items.count)])
    }

    static func pageCount(_ count: Int) -> Int {
        max(1, Int(ceil(Double(count) / Double(pageSize))))
    }
}

#if DEBUG
extension FavoriteScenes {
    static func selfTest() {
        // Real names from the library's own filename convention.
        let scene = "Coastline 10 (2008) - Nadia Frost - Scene 2, 480p.mp4"
        assert(credits(scene, favorite: "Nadia Frost"))
        assert(credits(scene, favorite: "nadia frost"), "matching is case-insensitive")
        assert(!credits(scene, favorite: "Nadia Kell"))

        // The whole reason this isn't `contains`: one name inside another.
        // "Rin" is a strict PREFIX of Rina and sits INSIDE Marina, so a bare
        // substring test would claim both. Only the standalone name counts.
        assert(!credits("Night Shift 3 (2004) - Rina Delacroix - Scene 1.mp4", favorite: "Rin"))
        assert(!credits("Whatever - Marina Kessler - Scene 1.mp4", favorite: "Rin"))
        assert(credits("Whatever - Rin Adler - Scene 1.mp4", favorite: "Rin"))
        // A repeated near-miss must not stop the scan before the real hit.
        assert(credits("Rina and Rin - Scene 1.mp4", favorite: "Rin"))

        // The extension is not part of the name, and a name is never empty.
        assert(!credits("Scene 1.mp4", favorite: ""))
        assert(!credits("", favorite: "Rin"))

        // Paging: the last page is short, and asking past the end is empty
        // rather than a crash.
        let items = (0..<70).map {
            Item(projectTitle: "P", projectFolder: URL(fileURLWithPath: "/p"),
                 file: URL(fileURLWithPath: "/p/\($0).mp4"), starred: true, via: nil)
        }
        assert(pageCount(items.count) == 3)
        assert(page(items, index: 0).count == pageSize)
        assert(page(items, index: 2).count == 10)
        assert(page(items, index: 3).isEmpty)
        // Never zero pages: an empty shelf still renders one, empty.
        assert(pageCount(0) == 1)
    }
}
#endif
