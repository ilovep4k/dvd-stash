import Foundation

// Masters: one lossless whole-title MKV per Title, kept beside the disc it
// came from in `Source/<disc>/MKV/`.
//
// See docs/adr/0002-marking-is-separate-from-rendering.md. A Disc is read once.
// Everything after that — moving a scene boundary, re-cutting, previewing,
// renaming from a breakdown that arrived later — happens against the local
// Master and costs an ffmpeg copy instead of another pass over the disc. That
// is the difference between "change your mind" costing seconds and costing a
// disc read each time.
//
// A Master is an INTERMEDIATE, not a Deliverable, which is why it does not
// live in `Scenes/` and why `Source/MKV/` is avoided entirely — this library
// already keeps scene masters awaiting an MP4 there, and everything in that
// folder is treated as owing an encode.
enum MasterStore {

    /// The filename carries the title's duration, so it doubles as the check
    /// that this Master really is that Title. Swap the disc in a folder and
    /// the expected name simply doesn't exist — no stale Master gets cut up
    /// under the wrong film's name.
    static func fileName(titleIndex: Int, duration: Double) -> String {
        String(format: "Title %02d - %ds.mkv", titleIndex, Int(duration.rounded()))
    }

    /// The DVDSource for a rip job's input, inferred from what it is on disk.
    static func source(for url: URL) -> DVDSource {
        if url.pathExtension.lowercased() == "iso" { return DVDSource(kind: .iso, url: url) }
        if url.lastPathComponent.uppercased() == "VIDEO_TS" {
            return DVDSource(kind: .videoTSFolder, url: url)
        }
        return DVDSource(kind: .looseVideoTS, url: url)
    }

    static func folder(sourceURL: URL, project: URL) -> URL {
        ProjectLayout.masterFolder(of: source(for: sourceURL), in: project)
    }

    /// Where this title's Master belongs.
    static func url(titleIndex: Int, duration: Double, sourceURL: URL, project: URL) -> URL {
        folder(sourceURL: sourceURL, project: project)
            .appendingPathComponent(fileName(titleIndex: titleIndex, duration: duration))
    }

    /// This title's Master if it is already on disk and big enough to be real.
    /// A rip killed part-way can leave a stub, and cutting scenes out of a stub
    /// produces scenes that look finished and aren't.
    static func existing(titleIndex: Int, duration: Double, sourceURL: URL, project: URL) -> URL? {
        let candidate = url(titleIndex: titleIndex, duration: duration,
                            sourceURL: sourceURL, project: project)
        let size = (try? FileManager.default.attributesOfItem(atPath: candidate.path)[.size] as? Int) ?? nil
        guard let size, size > 10_000_000 else { return nil }
        return candidate
    }

    /// Every Master this disc has, newest first — for the Recycle Bin and for
    /// showing what a disc has already given up.
    static func all(sourceURL: URL, project: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: folder(sourceURL: sourceURL, project: project),
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "mkv" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Move a freshly ripped title in as the Master. Returns where it landed,
    /// or nil if it could not be kept — in which case the caller still has its
    /// own copy and nothing is lost.
    @discardableResult
    static func keep(_ file: URL, titleIndex: Int, duration: Double,
                     sourceURL: URL, project: URL) -> URL? {
        let destination = url(titleIndex: titleIndex, duration: duration,
                              sourceURL: sourceURL, project: project)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: file, to: destination)
            AppleDouble.strip(destination)
            return destination
        } catch {
            return nil
        }
    }
}

#if DEBUG
extension MasterStore {
    static let selfTest: Void = {
        let project = URL(fileURLWithPath: "/library/Harbour Lights 6", isDirectory: true)
        let iso = project.appendingPathComponent("Source/HARBOUR_LIGHTS_06_DISC_ONE.ISO")
        let migrated = project.appendingPathComponent(
            "Source/HARBOUR_LIGHTS_06_DISC_ONE/HARBOUR_LIGHTS_06_DISC_ONE.ISO")

        // Compared as PATHS: appendingPathComponent(isDirectory: true) leaves a
        // trailing slash, so two URLs naming the same folder are not `==`.
        func masters(_ url: URL) -> String {
            folder(sourceURL: url, project: project).standardizedFileURL.path
        }
        // Same answer before and after the Original moves into its own folder,
        // so a rip started today is still found after the next Organize.
        assert(masters(iso) == masters(migrated))
        assert(masters(iso).hasSuffix("Source/HARBOUR_LIGHTS_06_DISC_ONE/MKV"))
        // Never the folder scene masters awaiting an MP4 live in.
        assert(masters(iso) != project.appendingPathComponent("Source/MKV").path)

        // Two discs in one project keep their Masters apart.
        let two = project.appendingPathComponent("Source/HARBOUR_LIGHTS_6_DISC_TWO.ISO")
        assert(masters(iso) != masters(two))

        // The duration in the name is the identity check.
        assert(fileName(titleIndex: 6, duration: 5325) == "Title 06 - 5325s.mkv")
        assert(fileName(titleIndex: 6, duration: 5325) != fileName(titleIndex: 6, duration: 4000))
    }()
}
#endif
