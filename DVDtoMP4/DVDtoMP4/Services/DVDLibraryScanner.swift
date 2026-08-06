import Foundation
import CryptoKit
import ImageIO

// DVDLibraryScanner: turns library folders into DVDProject models.
//
// The library (census of 145 real folders) mixes five layouts — ISO at root,
// ISO in Source/, VIDEO_TS/ subfolder, loose VIDEO_TS.IFO/VOB at the root, and
// ripped-only folders — plus "Disc 1"-style multi-disc containers. All are
// read as-is, forever; the scanner never migrates or writes anything.
final class DVDLibraryScanner {
    private let fm = FileManager.default

    private static let videoExtensions: Set<String> = ["mkv", "mp4", "avi", "mpg", "vob", "m4v", "mov"]
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png"]
    // "Disc 1", "DVD 2", "Volume 3", "Part 1", or a bare number
    private static let discContainerPattern = #"^(?:(?:disc|dvd|volume|part)\s*)?\d+$"#
    // fps / resolution tags that follow the title separator: "60fps", "480p"...
    private static let tagPattern = #"^(?:\d+fps|\d+[ip])$"#
    /// Folder names the library gives its own meaning. Never a film, wherever
    /// they turn up: not as a place a disc might hide, and not as a member of
    /// a collection — a split leaves the old `Source/` and `Metadata/` behind
    /// in the collection root, and they were being read as two extra projects.
    private static let conventionFolders: Set<String> = [
        "source", "sources", "scenes", "screens", "exported", "exported scenes",
        "video_ts", "audio_ts", "pics", "photos", "images", "@eadir",
        ProjectLayout.folderName.lowercased(),
    ]

    // MARK: - Library

    /// One project per immediate child folder of the library root. A child
    /// whose name starts with "!" or "~" is a COLLECTION parent — its own
    /// children become the projects, tagged with the collection name.
    func scanLibrary(root: URL) -> [DVDProject] {
        var projects: [DVDProject] = []
        for child in directoryChildren(of: root) {
            let name = child.lastPathComponent
            // The app's own folder is not a film. It sits at the root because
            // it belongs to the LIBRARY rather than to any one project, which
            // is exactly the shape a project has — so it read as one, with no
            // source and a cover made of somebody's headshot.
            if name.caseInsensitiveCompare(LibraryStore.folderName) == .orderedSame { continue }
            if name.hasPrefix("!") || name.hasPrefix("~") {
                let collection = name.drop { $0 == "!" || $0 == "~" || $0 == " " }
                for member in directoryChildren(of: child)
                where !Self.conventionFolders.contains(member.lastPathComponent.lowercased()) {
                    let project = scanProject(folder: member)
                    project.collection = String(collection)
                    project.searchBlob += "\n" + collection.lowercased()
                    projects.append(project)
                }
            } else {
                projects.append(scanProject(folder: child))
            }
        }
        return projects.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    private func directoryChildren(of url: URL) -> [URL] {
        ((try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? [])
            .filter { child in
                child.lastPathComponent != "@eaDir"
                    && (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
    }

    // MARK: - Scan cache
    // A full scan walks every project folder over SMB (~minutes on the NAS),
    // so the result is persisted per library root. Launch loads the cache
    // instantly; ONE cheap top-level listing detects added/removed folders
    // and triggers a background rescan. The Rescan button always does a full
    // scan.

    /// The library root's immediate child-folder names — the cheap freshness probe.
    func topLevelNames(root: URL) -> [String] {
        directoryChildren(of: root).map(\.lastPathComponent).sorted()
    }

    func loadCache(root: URL) -> (projects: [DVDProject], topLevelNames: [String], scanDate: Date)? {
        guard let cache = Self.cacheURL(for: root),
              let data = try? Data(contentsOf: cache),
              let cache = try? JSONDecoder().decode(LibraryCache.self, from: data),
              cache.rootPath == root.path
        else { return nil }
        return (cache.projects.map { $0.toProject() }, cache.topLevelNames, cache.scanDate)
    }

    /// Does the root actually answer right now?
    ///
    /// `contentsOfDirectory` THROWING and a genuinely empty folder both arrive
    /// as `[]` through `directoryChildren`, and the difference between those
    /// two is the entire library.
    func rootIsReachable(_ root: URL) -> Bool {
        (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                     options: [.skipsHiddenFiles])) != nil
    }

    /// Refused to write "the library is empty" over a library that had things
    /// in it — the caller can tell the user a scan found nothing.
    ///
    /// This happened for real on 2026-08-04: the NAS connection dropped, a
    /// scan ran against the dead mount, found zero projects, and persisted
    /// that. Every launch afterwards opened on an empty library from a 98-byte
    /// cache, which looks exactly like losing 320 projects. Nothing was lost —
    /// the cache is a disposable accelerator (ADR 0001) and every project's
    /// real state lives in its own folder — but "looks like it" is close
    /// enough to be worth never doing again.
    ///
    /// A root that lists nothing is a dropped mount far more often than it is
    /// hundreds of folders somebody deleted, so an empty result is only
    /// believed when the cache was empty too. A library genuinely emptied on
    /// purpose is cleared by pointing at a different root, or by the cache
    /// delete that already exists — both deliberate acts.
    @discardableResult
    func saveCache(root: URL, projects: [DVDProject]) -> Bool {
        if projects.isEmpty, let existing = loadCache(root: root), !existing.projects.isEmpty {
            return false
        }
        let cache = LibraryCache(
            rootPath: root.path,
            topLevelNames: topLevelNames(root: root),
            scanDate: Date(),
            projects: projects.map(ProjectDTO.init)
        )
        guard let data = try? JSONEncoder().encode(cache),
              let destination = Self.cacheURL(for: root) else { return false }
        try? data.write(to: destination, options: .atomic)
        return true
    }

    /// In the vault, and only there.
    ///
    /// This file is the single most revealing thing the app writes: 328 titles
    /// with their cast and tags in the search blob. It answers "what was in
    /// this collection" completely, in one read, and it used to sit in
    /// Application Support in the clear.
    private static var cacheDirectory: URL? { Vault.folder("Library Cache") }

    static func cacheURL(for root: URL) -> URL? {
        guard let cacheDirectory else { return nil }
        let digest = SHA256.hash(data: Data(root.path.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16)
        return cacheDirectory.appendingPathComponent("library-\(digest).json")
    }

    private struct LibraryCache: Codable {
        let rootPath: String
        let topLevelNames: [String]
        let scanDate: Date
        let projects: [ProjectDTO]
    }

    /// A source's identity for scan invalidation: mtime + size of the ISO (or
    /// the VIDEO_TS directory's mtime). Cached HandBrake scans are dropped
    /// when this changes.
    static func sourceStamp(for source: DVDSource) -> String {
        let values = try? source.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(Int(mtime))-\(values?.fileSize ?? 0)"
    }

    /// Codable mirror of DVDProject (which is an @Observable class).
    private struct ProjectDTO: Codable {
        var path: String
        var title: String
        var performers: [String]
        var tags: [String]
        var year: Int?
        var sourceKind: String?
        var sourcePath: String?
        var additionalSourcePaths: [String]?
        var discs: [ProjectDTO]
        var coverFront: String?
        var coverBack: String?
        var artwork: [String]
        var sceneFiles: [String]
        var metadataMD: String?
        var hasBreakdown: Bool?
        var legacyTxtFiles: [String]
        var isOrganized: Bool
        var collection: String?
        var searchBlob: String
        var dateAdded: Date?
        var dateModified: Date?
        var discInfoPath: String?
        var discSummary: String?
        var mainTitleVideo: String?
        var fieldCadence: String?
        var fieldCadenceDetail: String?
        // HandBrake scan persisted with the identity of the source it came
        // from — restored only while the source is unchanged.
        var scan: ScanDTO?
        var scanSourceStamp: String?
        // EVERY disc's scan, keyed by source path. Only the active disc's scan
        // used to survive a relaunch, so a two-disc set that had already been
        // read end to end came back knowing one disc, and switching to the
        // other paid for the whole disc pass again. scanOtherDiscs was doing
        // the work; the cache was throwing it away.
        var scansBySourcePath: [String: ScanDTO]?

        init(_ p: DVDProject) {
            path = p.folderURL.path
            title = p.title
            performers = p.performers
            tags = p.tags
            year = p.year
            sourceKind = p.source.map { $0.kind.rawValue }
            sourcePath = p.source?.url.path
            additionalSourcePaths = p.additionalSources.isEmpty ? nil : p.additionalSources.map(\.url.path)
            discs = p.discs.map(ProjectDTO.init)
            coverFront = p.coverFront?.path
            coverBack = p.coverBack?.path
            artwork = p.artwork.map(\.path)
            sceneFiles = p.sceneFiles.map(\.path)
            metadataMD = p.metadataMD?.path
            hasBreakdown = p.hasBreakdown
            legacyTxtFiles = p.legacyTxtFiles.map(\.path)
            isOrganized = p.isOrganized
            collection = p.collection
            searchBlob = p.searchBlob
            dateAdded = p.dateAdded
            dateModified = p.dateModified
            discInfoPath = p.discInfoMD?.path
            discSummary = p.discSummary
            mainTitleVideo = p.mainTitleVideo
            fieldCadence = p.fieldCadence
            fieldCadenceDetail = p.fieldCadenceDetail
            scan = p.scan.map(ScanDTO.init)
            // Reuse the stamp the scan was loaded with when we have it —
            // re-stat'ing every scanned source on each cache save is another
            // pile of NAS round trips.
            scanSourceStamp = p.source.flatMap {
                p.scan != nil ? (p.scanStamp ?? DVDLibraryScanner.sourceStamp(for: $0)) : nil
            }
            scansBySourcePath = p.scansBySource.isEmpty
                ? nil
                : p.scansBySource.reduce(into: [:]) { $0[$1.key.path] = ScanDTO($1.value) }
        }

        func toProject() -> DVDProject {
            // EVERY URL here passes isDirectory: explicitly. Without it,
            // URL(fileURLWithPath:) stats the path to decide — and these
            // paths live on the NAS, so rebuilding 301 cached projects fired
            // thousands of SMB round trips and took 16 SECONDS. With the
            // flag it is pure string work. ponytail: never construct a file
            // URL from a cached path without saying what it is.
            func file(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: false) }
            let p = DVDProject(folderURL: URL(fileURLWithPath: path, isDirectory: true))
            p.title = title
            p.performers = performers
            p.tags = tags
            p.year = year
            if let kindRaw = sourceKind, let kind = DVDSourceKind(rawValue: kindRaw), let sourcePath {
                // Only an .iso is a file; both VIDEO_TS layouts are folders.
                p.source = DVDSource(kind: kind,
                                     url: URL(fileURLWithPath: sourcePath, isDirectory: kind != .iso))
            }
            p.additionalSources = (additionalSourcePaths ?? []).map {
                DVDSource(kind: .iso, url: URL(fileURLWithPath: $0, isDirectory: false))
            }
            p.discs = discs.map { $0.toProject() }
            p.coverFront = coverFront.map(file)
            p.coverBack = coverBack.map(file)
            p.artwork = artwork.map(file)
            p.sceneFiles = sceneFiles.map(file)
            p.metadataMD = metadataMD.map(file)
            p.hasBreakdown = hasBreakdown ?? false
            p.legacyTxtFiles = legacyTxtFiles.map(file)
            p.isOrganized = isOrganized
            p.collection = collection
            p.searchBlob = searchBlob
            p.dateAdded = dateAdded
            p.dateModified = dateModified
            p.discInfoMD = discInfoPath.map(file)
            p.discSummary = discSummary
            p.mainTitleVideo = mainTitleVideo
            p.fieldCadence = fieldCadence
            p.fieldCadenceDetail = fieldCadenceDetail
            // Restore the scan and remember the stamp it came from; the
            // ViewModel verifies stamps in the background after the library
            // is on screen (each check is an SMB round trip).
            if let scan, scanSourceStamp != nil, p.source != nil {
                p.scan = scan.toResult()
                p.scanStamp = scanSourceStamp
            }
            // isDirectory is guessed from the extension for the same reason as
            // above: statting these paths is an SMB round trip each, and there
            // is one per disc in the library.
            for (path, dto) in scansBySourcePath ?? [:] {
                let isISO = (path as NSString).pathExtension.lowercased() == "iso"
                p.scansBySource[URL(fileURLWithPath: path, isDirectory: !isISO)] = dto.toResult()
            }
            return p
        }
    }

    private struct ScanDTO: Codable {
        var mainFeature: Int
        var titles: [TitleDTO]
        /// Human Role overrides, mirrored from the project's own scan record so
        /// a relaunch doesn't show the proposal again before that file is read.
        /// The file is still the truth; this is the accelerator (ADR 0001).
        var roles: [String: RoleDTO]?

        struct RoleDTO: Codable {
            var role: String
            var reason: String
        }

        struct TitleDTO: Codable {
            var index: Int
            var duration: Double
            var chapters: [ChapterDTO]
        }

        struct ChapterDTO: Codable {
            var index: Int
            var startTime: Double
            var duration: Double
            var name: String?
        }

        init(_ result: HandBrakeScanResult) {
            mainFeature = result.mainFeature
            let overrides = result.roles.filter(\.value.userSet)
            roles = overrides.isEmpty ? nil : overrides.reduce(into: [:]) {
                $0["\($1.key)"] = RoleDTO(role: $1.value.role.rawValue, reason: $1.value.reason)
            }
            titles = result.titles.map { t in
                TitleDTO(index: t.index, duration: t.duration,
                         chapters: t.chapters.map {
                             ChapterDTO(index: $0.index, startTime: $0.startTime,
                                        duration: $0.duration, name: $0.name)
                         })
            }
        }

        func toResult() -> HandBrakeScanResult {
            var result = HandBrakeScanResult(
                titles: titles.map { t in
                    HandBrakeTitle(index: t.index, duration: t.duration,
                                   chapters: t.chapters.map {
                                       HandBrakeChapter(index: $0.index, startTime: $0.startTime,
                                                        duration: $0.duration, name: $0.name)
                                   })
                },
                mainFeature: mainFeature
            )
            for (key, dto) in roles ?? [:] {
                guard let index = Int(key), let role = TitleRole(rawValue: dto.role) else { continue }
                result.roles[index] = TitleRoleChoice(role: role, reason: dto.reason, userSet: true)
            }
            return result
        }
    }

    // MARK: - Project

    func scanProject(folder: URL) -> DVDProject {
        let project = DVDProject(folderURL: folder)
        parseName(folder.lastPathComponent, into: project)
        let dates = try? folder.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        project.dateAdded = dates?.creationDate
        project.dateModified = dates?.contentModificationDate
        project.source = detectSource(in: folder)
        var seenSources = Set<URL>()
        project.additionalSources = detectAdditionalSources(in: folder, besides: project.source)
            .filter { seenSources.insert($0.url).inserted }
        if project.source == nil {
            project.discs = discContainers(in: folder)
        }
        discoverAssets(in: folder, into: project)
        readDiscInfo(into: project)
        project.isOrganized = ["Source", "Sources", "source", "Scenes", "Screens", "Images", "Exported"]
            .contains { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }

        // Search haystack: names + parsed fields + the whole metadata.md when
        // present, so cast/studio/scene text from the websites is findable —
        // plus the disc facts, so "interlaced" / "progressive" / fps filter.
        var blob = [folder.lastPathComponent, project.title,
                    project.performers.joined(separator: " "),
                    project.tags.joined(separator: " ")]
        if let md = project.metadataMD, let text = try? String(contentsOf: md, encoding: .utf8) {
            blob.append(text)
            // While the file is open anyway: does it carry a scene breakdown?
            // A "## Scene Breakdown" heading, or the numbered "Scene N:" lines
            // ProjectMetadataService writes under it.
            let lower = text.lowercased()
            project.hasBreakdown = lower.contains("scene breakdown")
                || text.range(of: #"(?m)^\s*(?:[-*]\s*)?Scene \d+\s*:"#,
                              options: .regularExpression) != nil
        }
        if let summary = project.discSummary { blob.append(summary) }
        if let main = project.mainTitleVideo { blob.append("main " + main) }
        project.searchBlob = blob.joined(separator: "\n").lowercased()
        return project
    }

    /// Find disc-info.md (Scan Disc writes it next to the source) and lift
    /// its headline facts: the Summary line and the main title's fps +
    /// interlace verdict — the metric that says whether a disc can become
    /// 60 fps (interlaced) or stays 30 (progressive).
    private func readDiscInfo(into project: DVDProject) {
        // metadata.md's "## Disc" section is where scans write now. Old
        // projects still carry a disc-info.md; it is read as a fallback and
        // never written again.
        if let text = try? String(contentsOf: project.folderURL.appendingPathComponent("metadata.md"),
                                  encoding: .utf8), text.contains("\n## Disc") {
            for line in text.components(separatedBy: "\n") {
                if line.hasPrefix("- Summary: ") {
                    project.discSummary = String(line.dropFirst("- Summary: ".count))
                } else if line.hasPrefix("- Main title: ") {
                    project.mainTitleVideo = String(line.dropFirst("- Main title: ".count))
                }
            }
            if project.discSummary != nil { return }
        }
        var candidates = [project.folderURL.appendingPathComponent("disc-info.md"),
                          project.folderURL.appendingPathComponent("Source/disc-info.md")]
        if let source = project.source {
            candidates.append(source.url.deletingLastPathComponent().appendingPathComponent("disc-info.md"))
            candidates.append(source.url.appendingPathComponent("disc-info.md"))
        }
        guard let info = candidates.first(where: { fm.fileExists(atPath: $0.path) }),
              let text = try? String(contentsOf: info, encoding: .utf8) else { return }
        project.discInfoMD = info
        var inMainTitle = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("- Summary: ") {
                project.discSummary = String(line.dropFirst("- Summary: ".count))
            } else if line.hasPrefix("## Title ") {
                inMainTitle = line.contains("(main)")
            } else if inMainTitle, line.hasPrefix("- Video: ") {
                // "- Video: mpeg2, 720×480 (…), 29.970 fps, interlaced"
                // → keep the fps + scan-type tail.
                let parts = String(line.dropFirst("- Video: ".count))
                    .components(separatedBy: ", ")
                let tail = parts.filter { $0.hasSuffix("fps") || $0 == "interlaced" || $0 == "progressive" }
                if !tail.isEmpty { project.mainTitleVideo = tail.joined(separator: ", ") }
                inMainTitle = false
            }
        }
    }

    // MARK: - Name parsing

    /// "Title - Performer, Performer - 60fps" → title / performers / tags.
    /// A numeric-only component is a release number and stays in the title
    /// ("Title - 01" is a release, not a performer).
    private func parseName(_ name: String, into project: DVDProject) {
        var components = name.components(separatedBy: " - ").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard !components.isEmpty else { return }

        var title = components.removeFirst()
        for component in components {
            if component.range(of: Self.tagPattern, options: [.regularExpression, .caseInsensitive]) != nil {
                project.tags.append(component)
            } else if component.range(of: #"^\d+$"#, options: .regularExpression) != nil {
                title += " - \(component)"
            } else if project.performers.isEmpty {
                project.performers = component.components(separatedBy: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
            } else {
                project.tags.append(component)
            }
        }

        if let match = title.range(of: #"\((\d{4})\)"#, options: .regularExpression) {
            project.year = Int(title[match].dropFirst().dropLast())
            title = title.replacingCharacters(in: match, with: "").trimmingCharacters(in: .whitespaces)
        }
        project.title = title
    }

    // MARK: - Source detection

    /// Priority: Source/*.iso → root *.iso → Source/ or root VIDEO_TS/ →
    /// loose VIDEO_TS.IFO (Source/ or root) → none.
    private func detectSource(in folder: URL) -> DVDSource? {
        let dirs = sourceSearchDirs(in: folder)

        for dir in dirs + [folder] {
            if let iso = isoFiles(in: dir).first {
                return DVDSource(kind: .iso, url: iso)
            }
        }
        for dir in dirs + [folder] {
            let vts = dir.appendingPathComponent("VIDEO_TS")
            if fm.fileExists(atPath: vts.appendingPathComponent("VIDEO_TS.IFO").path) {
                return DVDSource(kind: .videoTSFolder, url: vts)
            }
        }
        for dir in dirs + [folder] {
            if fm.fileExists(atPath: dir.appendingPathComponent("VIDEO_TS.IFO").path) {
                return DVDSource(kind: .looseVideoTS, url: dir)
            }
        }
        // Layout six: the disc sits in a subfolder of its own —
        // "Me Lend U Long Time 6/Me Lend U Long Time 6 [DVD9]/….ISO". Only
        // reached when nothing was found in the usual places.
        for child in nestedSourceCandidates(in: folder) {
            if let iso = isoFiles(in: child).first {
                return DVDSource(kind: .iso, url: iso)
            }
            let vts = child.appendingPathComponent("VIDEO_TS")
            if fm.fileExists(atPath: vts.appendingPathComponent("VIDEO_TS.IFO").path) {
                return DVDSource(kind: .videoTSFolder, url: vts)
            }
            if fm.fileExists(atPath: child.appendingPathComponent("VIDEO_TS.IFO").path) {
                return DVDSource(kind: .looseVideoTS, url: child)
            }
        }
        return nil
    }

    /// Where a disc can sit inside a project, in priority order: `Source/`
    /// itself, then one level down — `Source/<disc name>/`, which is where a
    /// disc lives once it has its own folder beside its Masters. Both layouts
    /// are read forever; nothing is migrated here (that only happens inside
    /// Organize, deliberately).
    private func sourceSearchDirs(in folder: URL) -> [URL] {
        let roots = ["Source", "Sources", "source"]
            .map { folder.appendingPathComponent($0) }
            .filter { fm.fileExists(atPath: $0.path) }
        // MKV/ holds Masters, never an Original — skipping it saves a listing
        // per disc folder and stops a stray file there reading as a source.
        return roots + roots.flatMap(directoryChildren).filter {
            $0.lastPathComponent.lowercased() != ProjectLayout.masterFolderName.lowercased()
        }
    }

    /// Immediate subfolders that could hold a disc — everything except the
    /// library's own conventions and "Disc N" containers (those become their
    /// own child projects).
    private func nestedSourceCandidates(in folder: URL) -> [URL] {
        return directoryChildren(of: folder).filter { child in
            let name = child.lastPathComponent.lowercased()
            return !Self.conventionFolders.contains(name)
                && child.lastPathComponent.range(of: Self.discContainerPattern,
                                                 options: [.regularExpression, .caseInsensitive]) == nil
        }
    }

    /// Every other disc in the same folder: the ISOs `detectSource` passed
    /// over, in name order.
    private func detectAdditionalSources(in folder: URL, besides primary: DVDSource?) -> [DVDSource] {
        guard let primary else { return [] }
        var found: [DVDSource] = []
        for dir in sourceSearchDirs(in: folder) + [folder] + nestedSourceCandidates(in: folder) {
            for iso in isoFiles(in: dir) where iso != primary.url {
                found.append(DVDSource(kind: .iso, url: iso))
            }
            // A second disc with its own folder is a VIDEO_TS tree just as
            // often as an ISO — a set with disc one ripped and disc two imaged
            // showed only one disc before this.
            let vts = dir.appendingPathComponent("VIDEO_TS")
            if vts != primary.url, fm.fileExists(atPath: vts.appendingPathComponent("VIDEO_TS.IFO").path) {
                found.append(DVDSource(kind: .videoTSFolder, url: vts))
            }
        }
        return found
    }

    private func isoFiles(in dir: URL) -> [URL] {
        ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                      options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "iso" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// "Disc 1"-style child folders that themselves contain a source.
    private func discContainers(in folder: URL) -> [DVDProject] {
        let children = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        return children
            .filter { url in
                guard url.lastPathComponent != "@eaDir",
                      (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                      url.lastPathComponent.range(of: Self.discContainerPattern,
                                                  options: [.regularExpression, .caseInsensitive]) != nil
                else { return false }
                return true
            }
            .map { scanProject(folder: $0) }
            .filter { $0.source != nil }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    // MARK: - Assets

    enum CoverRole { case front, back }

    /// Cover naming in the wild: cover-front, cover_front, coverfront,
    /// front-cover, front, back-cover, rear, "Title - cover", … Squash the
    /// stem to alphanumerics and classify. Word-substring traps like
    /// "discovery" (contains "cover") or "Bareback" (contains "back") stay
    /// unclassified. Mirrors organize-dvd.zsh's normalize_covers.
    static func coverRole(of url: URL) -> CoverRole? {
        let squashed = url.deletingPathExtension().lastPathComponent.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        let backExact: Set<String> = ["back", "rear", "coverback", "backcover", "rearcover", "coverrear"]
        let frontExact: Set<String> = ["front", "cover", "coverfront", "frontcover"]
        if backExact.contains(squashed)
            || (squashed.contains("cover") && (squashed.contains("back") || squashed.contains("rear"))) {
            return .back
        }
        if frontExact.contains(squashed)
            || (squashed.contains("cover") && squashed.contains("front"))
            || (squashed.hasSuffix("cover") && squashed.count > 5) {
            return .front
        }
        return nil
    }

    /// How good a match this filename is for its role — LOWER wins. Files are
    /// read in alphabetical order, and first-wins handed the cover to
    /// "BlueHarbour3-cover.jpg" over the canonical "cover-front.jpg"
    /// sitting right beside it. A named-exactly-right file always wins.
    static func coverRank(of url: URL) -> Int {
        let squashed = url.deletingPathExtension().lastPathComponent.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        switch squashed {
        case "coverfront", "frontcover", "coverback", "backcover", "rearcover", "coverrear": return 0
        case "cover", "front", "back", "rear": return 1
        default:
            // "…-cover" / "…front…" — a real match, but a weaker one.
            return squashed.contains("front") || squashed.contains("back") ? 2 : 3
        }
    }

    /// Double-wide full-wrap scans (front+back combined in one image) are
    /// wider than tall — a real DVD cover is portrait. Header-only read.
    static func isDoubleWide(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Double,
              let height = props[kCGImagePropertyPixelHeight] as? Double, height > 0 else { return false }
        return width / height > 1.15
    }

    #if DEBUG
    /// Classification pinned against the traps that matter.
    private static let coverRoleSelfTest: Void = {
        func role(_ name: String) -> CoverRole? { coverRole(of: URL(fileURLWithPath: "/x/\(name)")) }
        assert(role("cover-front.jpg") == .front)
        assert(role("cover_front.jpg") == .front)
        assert(role("coverfront.jpg") == .front)
        assert(role("front-cover.png") == .front)
        assert(role("front.jpg") == .front)
        assert(role("My Title - cover.jpg") == .front)
        assert(role("cover-back.jpg") == .back)
        assert(role("back_cover.jpg") == .back)
        assert(role("coverback.jpg") == .back)
        assert(role("rear.jpg") == .back)
        assert(role("discovery.jpg") == nil)
        // The real failure: an alphabetically-earlier "…-cover.jpg" must not
        // beat the canonical cover-front.jpg beside it.
        assert(coverRank(of: URL(fileURLWithPath: "/x/cover-front.jpg")) <
               coverRank(of: URL(fileURLWithPath: "/x/BlueHarbour3-cover.jpg")))
        assert(coverRank(of: URL(fileURLWithPath: "/x/cover.jpg")) <
               coverRank(of: URL(fileURLWithPath: "/x/BlueHarbour3-cover.jpg")))
        assert(role("Bareback Riders.jpg") == nil)
        assert(role("screenshot.jpg") == nil)
    }()
    #endif

    private func discoverAssets(in folder: URL, into project: DVDProject) {
        #if DEBUG
        _ = Self.coverRoleSelfTest
        #endif
        let rootFiles = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []

        var frontRank = Int.max, backRank = Int.max
        for url in rootFiles {
            let ext = url.pathExtension.lowercased()
            // "cover-front.incoming.jpg" is a download awaiting a yes/no —
            // not artwork, and certainly not the cover.
            if url.deletingPathExtension().pathExtension == "incoming" { continue }
            if Self.imageExtensions.contains(ext) {
                project.artwork.append(url)
                let rank = Self.coverRank(of: url)
                switch Self.coverRole(of: url) {
                case .front where rank < frontRank:
                    project.coverFront = url
                    frontRank = rank
                case .back where rank < backRank:
                    project.coverBack = url
                    backRank = rank
                default: break
                }
            } else if ext == "txt" {
                project.legacyTxtFiles.append(url)
            } else if url.lastPathComponent == "metadata.md" {
                project.metadataMD = url
            }
        }
        // No explicit cover-front? Fall back to any cover-ish portrait image,
        // then any portrait image — never a double-wide full-wrap scan.
        if project.coverFront == nil {
            let portraits = project.artwork.filter { !Self.isDoubleWide($0) }
            project.coverFront = portraits.first {
                $0.lastPathComponent.lowercased().contains("cover")
            } ?? portraits.first
        }

        // Exported video: Scenes/ is the convention; Exported/ and
        // "Exported Scenes"/ (root or next to a Source/ ISO) are older
        // hand-made layouts still out there in the library. Any other folder
        // the user marked (a "110_natural_10" holding the MKVs) joins them.
        var videoDirs = [folder.appendingPathComponent("Scenes"),
                         folder.appendingPathComponent("Scenes").appendingPathComponent("Extras"),
                         // Lossless masters now live with the disc they came
                         // from; Scenes/ is the finished shelf.
                         folder.appendingPathComponent("Source").appendingPathComponent("MKV"),
                         folder.appendingPathComponent("Exported"),
                         folder.appendingPathComponent("Exported Scenes")]
        videoDirs += markedScenesFolders(in: folder)
        if let source = project.source, source.kind == .iso {
            videoDirs.append(source.url.deletingLastPathComponent().appendingPathComponent("Exported"))
        }
        var seen = Set<String>()
        for dir in videoDirs {
            guard seen.insert(dir.path).inserted else { continue }
            let files = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? []
            project.sceneFiles += files
                .filter { Self.videoExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
    }

    // MARK: - Scenes-folder marking

    /// Dropped inside a folder to say "the rips live here" whatever it is
    /// called. A file, not a database: it survives folder renames, travels
    /// with the folder to another Mac, and needs no key that can go stale.
    static let scenesMarkerName = ".dvdtomp4-scenes"

    /// A scenes folder by convention (Scenes/, Exported/) or by marker.
    static func isScenesFolder(_ url: URL) -> Bool {
        if ["scenes", "exported", "exported scenes"].contains(url.lastPathComponent.lowercased()) {
            return true
        }
        return FileManager.default.fileExists(
            atPath: url.appendingPathComponent(scenesMarkerName).path)
    }

    /// Write (or clear) the marker. Returns false only if the write failed.
    @discardableResult
    static func setScenesFolder(_ url: URL, marked: Bool) -> Bool {
        let marker = url.appendingPathComponent(scenesMarkerName)
        if marked {
            return (try? Data().write(to: marker)) != nil
        }
        try? FileManager.default.removeItem(at: marker)
        return true
    }

    /// Marked subfolders of a project (one NAS listing, hidden files skipped
    /// by the marker check itself).
    private func markedScenesFolders(in folder: URL) -> [URL] {
        let children = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        return children.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                && FileManager.default.fileExists(
                    atPath: $0.appendingPathComponent(Self.scenesMarkerName).path)
        }
    }
}
