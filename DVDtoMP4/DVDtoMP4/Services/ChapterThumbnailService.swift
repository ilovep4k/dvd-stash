import Foundation
import AppKit
import CryptoKit

// One decoded frame at the START of every chapter of a DVD title, straight
// off the VOBs — no rip, no transcode. The byte position of each chapter
// comes from the disc's own IFO tables (title → PGC program → cell → first
// sector), so the frame really is the chapter's first GOP, not a bitrate-
// estimated seek (ffmpeg's timestamp seek is unusable here: VOB PTS resets
// at cell boundaries). ~0.1 s per chapter over SMB.
//
// This library's ISOs are decrypted rips, so direct VOB reads decode clean.
// A still-scrambled disc is caught by the PES scrambling bits and reported
// instead of producing garbage frames.

/// A cached chapter-start frame plus its mean luma (YAVG, 0–255; 16 ≈ video
/// black — a fade-in). Darkness drives scene auto-detection.
struct ChapterThumb: Sendable {
    let url: URL
    let yavg: Double
}

enum ChapterThumbError: LocalizedError, Equatable {
    case scrambled
    case noVideoTS
    case ffmpegMissing
    case ifoParse(String)
    /// Frames are film. There is nowhere to put them with the vault closed,
    /// and Application Support is not an answer — see `LibraryStore.fast`.
    case noVault

    var errorDescription: String? {
        switch self {
        case .scrambled: "Disc is CSS-scrambled — direct frame reads would be garbage"
        case .noVideoTS: "No VIDEO_TS structure found"
        case .ffmpegMissing: "ffmpeg not found"
        case .ifoParse(let detail): "IFO parse failed: \(detail)"
        case .noVault: "The vault is closed — open it to decode frames"
        }
    }
}

final class ChapterThumbnailService {

    /// 720 px — a DVD frame's own width, so nothing is thrown away and nothing
    /// is invented. These were 320 px back when the only thing that showed
    /// them was a Scene Ripper chip about 64 pt wide. They are now the poster
    /// frame on a scene card that renders 210–420 pt (420–840 px at 2×), where
    /// a 320 px source is being upscaled almost 3× and looks it.
    static let frameWidth = 720

    /// ffmpeg's mjpeg qscale is 2 (best) to 31 (worst), and this was 20 —
    /// close to the floor. On noisy DVD source that is visible blocking. At 4
    /// a frame goes 2.4 KB → 15 KB, so a whole disc's chapters cost a few
    /// hundred KB; the entire cache today is 18 MB.
    /// One shared answer to "what quality does this app store images at".
    /// Was a local 4 (~88); medium is 7.
    static let frameQuality = ImageOptimizer.ffmpegQuality

    /// How many frames decode at once. One at a time left the NAS link about
    /// half idle; see the note on the decode loop for the measurements.
    static let frameConcurrency = 8

    /// Bumped when `frameWidth`/`frameQuality` change. A cache written by an
    /// older version is wiped rather than served, because a stale 320 px frame
    /// is indistinguishable from a fresh one until you look at it.
    private static let cacheVersion = 2

    /// What `loadCache` last said about a directory.
    ///
    /// `loadCache` is a JSON read plus a `fileExists` PER CHAPTER — call it
    /// thirty-five filesystem calls for a real title — and `sceneThumb` asks
    /// for it once per scene card, from inside a view body. Against
    /// Application Support that was free. Against the library it is thirty-five
    /// SMB round trips per card per render, on the main thread, which is what
    /// "the app freezes when I click on anything" actually was.
    ///
    /// Only this service writes these files, so the memo is invalidated exactly
    /// rather than by a timeout: `saveCache` and `wipeIfStale` drop what they
    /// touch. `adoptLegacyFrames` gets the same benefit for free — it is a
    /// one-shot migration that was re-listing two directories on every call.
    private static var memo: [String: [Int: ChapterThumb]] = [:]
    private static let memoLock = NSLock()

    private static func forget(dir: URL) {
        memoLock.lock()
        memo[dir.path] = nil
        memoLock.unlock()
    }

    /// Cache-only lookup — never mounts or reads the source. Partial results
    /// count (a killed run resumes): the caller decides "complete" by count.
    static func cached(source: URL, titleIndex: Int) -> [Int: ChapterThumb] {
        guard let dir = cacheDir(source: source, title: titleIndex) else { return [:] }
        memoLock.lock()
        let hit = memo[dir.path]
        memoLock.unlock()
        if let hit { return hit }

        // First look at a disc brings its already-decoded frames across from
        // the old local cache — one disc, when you open it, never a sweep.
        adoptLegacyFrames(source: source, title: titleIndex)
        let loaded = loadCache(dir: dir)
        memoLock.lock()
        memo[dir.path] = loaded
        memoLock.unlock()
        return loaded
    }

    /// How far into a chapter a POSTER frame is taken.
    ///
    /// A chapter's first frame is the fade-in — black by definition on these
    /// discs, and often a date stamp burned over black. That blackness is
    /// exactly what `ChapterRipSession.detectScenes` reads to find a scene
    /// start, so frame 0 has to keep being decoded and kept. A poster wants
    /// the opposite: something a person can recognise on a shelf. So they are
    /// two different frames of the same chapter, not one frame with two jobs.
    static let posterOffset = 6

    /// The already-decoded poster frame for a chapter, or nil if nobody has
    /// asked for it yet. Same cache and same naming as any other scrub frame.
    static func cachedPoster(source: URL, titleIndex: Int, chapter: Int) -> URL? {
        guard let dir = cacheDir(source: source, title: titleIndex) else { return nil }
        let jpg = dir.appendingPathComponent(String(format: "ch%02d_o%d.jpg", chapter, posterOffset))
        return FileManager.default.fileExists(atPath: jpg.path) ? jpg : nil
    }

    /// Decode (or serve) the poster frame for a chapter.
    func posterFrame(source: URL, titleIndex: Int, chapter: Int,
                     chapterDuration: Double) async throws -> URL {
        try await scrubFrame(source: source, titleIndex: titleIndex, chapter: chapter,
                             offsetSeconds: Self.posterOffset,
                             chapterDuration: chapterDuration).url
    }

    /// Extract the first frame of chapters 1…chapterCount of the given title.
    /// `onThumb` fires per chapter as frames appear so the UI can stream them
    /// in. Already-cached chapters are served, not re-decoded, and the cache
    /// index updates after every frame — generated frames are remembered even
    /// if the run is cut short.
    func thumbnails(source: URL, titleIndex: Int, chapterCount: Int,
                    onThumb: @escaping @Sendable (Int, ChapterThumb) -> Void) async throws -> [Int: ChapterThumb] {
        guard let dir = Self.cacheDir(source: source, title: titleIndex) else {
            throw ChapterThumbError.noVault
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var out = Self.loadCache(dir: dir)
        for (chapter, thumb) in out.sorted(by: { $0.key < $1.key }) {
            onThumb(chapter, thumb)
        }
        if out.count >= chapterCount { return out }

        guard let ffmpeg = FFmpegService.findInPath("ffmpeg") else { throw ChapterThumbError.ffmpegMissing }
        let videoTS = try await Self.resolveVideoTS(source: source)
        let cells = try Self.chapterOffsets(videoTS: videoTS, titleIndex: titleIndex)
        if let first = cells.first, Self.scrambledSectorCount(vob: first.vob, offset: first.offset) > 0 {
            throw ChapterThumbError.scrambled
        }

        // Decoded several at a time rather than one after another. A frame is
        // mostly WAITING — SMB round trip, seek, one GOP — so a single decode
        // leaves the link idle: measured on this NAS, one stream reads
        // 68 MB/s where two read 158 MB/s aggregate. Cold frames off a real
        // disc came out at 283 ms each serially and 182 ms at eight abreast.
        //
        // Eight, not sixteen: sixteen measured 166 ms, a further 9% for twice
        // the processes, and these run while somebody is using the window.
        let todo = cells.filter { $0.chapter <= chapterCount && out[$0.chapter] == nil }
        await withTaskGroup(of: (Int, ChapterThumb)?.self) { group in
            var next = 0
            func submit() {
                guard next < todo.count, !Task.isCancelled else { return }
                let cell = todo[next]
                next += 1
                group.addTask {
                    let jpg = dir.appendingPathComponent(String(format: "ch%02d.jpg", cell.chapter))
                    // Metadata sidecar goes to the system temp dir — its path
                    // has no spaces, which the filtergraph option parser cares
                    // about. Its UUID is what keeps concurrent decodes from
                    // reading each other's luma.
                    let meta = FileManager.default.temporaryDirectory
                        .appendingPathComponent("chthumb-\(UUID().uuidString).txt")
                    defer { try? FileManager.default.removeItem(at: meta) }
                    try? await Self.run(ffmpeg, [
                        "-nostdin", "-loglevel", "error",
                        "-skip_initial_bytes", String(cell.offset),
                        "-i", cell.vob.path,
                        "-map", "0:v:0", "-frames:v", "1",
                        "-vf", "signalstats,metadata=print:file=\(meta.path),scale=\(Self.frameWidth):-2",
                        "-q:v", String(Self.frameQuality), "-y", jpg.path,
                    ])
                    guard FileManager.default.fileExists(atPath: jpg.path),
                          let yavg = Self.parseYAVG(meta) else { return nil }
                    return (cell.chapter, ChapterThumb(url: jpg, yavg: yavg))
                }
            }
            for _ in 0..<Self.frameConcurrency { submit() }
            // Collected here, on one thread, so `out` and the cache file still
            // have exactly one writer — the frames are what run in parallel,
            // not the bookkeeping.
            for await result in group {
                if let (chapter, thumb) = result {
                    out[chapter] = thumb
                    Self.saveCache(dir: dir, thumbs: out)
                    onThumb(chapter, thumb)
                }
                submit()
            }
        }
        return out
    }

    /// How far the frame-exact decode-and-discard path reaches. Past this,
    /// seeks go byte-proportional inside the chapter's cell span — constant
    /// time at any depth, VBR-approximate position (fine for a scrub bar).
    static let exactScrubWindow = 12

    /// One frame `offsetSeconds` past a chapter's start — scrub arrows,
    /// timeline clicks, and chip playback. Near offsets decode-and-discard
    /// from the exact cell start with a frame-count select (VOB timestamps
    /// reset at cells, frame counts can't lie). Cached per (chapter, offset)
    /// so stepping back — or replaying — is instant.
    func scrubFrame(source: URL, titleIndex: Int, chapter: Int, offsetSeconds: Int,
                    chapterDuration: Double) async throws -> ChapterThumb {
        guard let dir = Self.cacheDir(source: source, title: titleIndex) else {
            throw ChapterThumbError.noVault
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Scrub frames are found by filename, never through the index, so this
        // path has to ask about staleness itself.
        Self.wipeIfStale(dir: dir)
        if offsetSeconds <= 0, let base = Self.loadCache(dir: dir)[chapter] { return base }
        let jpg = dir.appendingPathComponent(String(format: "ch%02d_o%d.jpg", chapter, offsetSeconds))
        if FileManager.default.fileExists(atPath: jpg.path) {
            return ChapterThumb(url: jpg, yavg: 0)   // yavg only matters at offset 0
        }
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg") else { throw ChapterThumbError.ffmpegMissing }
        let videoTS = try await Self.resolveVideoTS(source: source)
        let cells = try Self.chapterOffsets(videoTS: videoTS, titleIndex: titleIndex)
        guard let cell = cells.first(where: { $0.chapter == chapter }) else {
            throw ChapterThumbError.ifoParse("chapter \(chapter) not in title \(titleIndex)")
        }

        let vob: URL
        let localOffset: Int64
        var selectFilter = ""
        if offsetSeconds <= Self.exactScrubWindow {
            // Frame-exact: decode from the cell start, keep frame N.
            // ponytail: NTSC 29.97 assumed — this library is 30/60 fps; a PAL
            // disc would step 1.2 s per press, which is fine for peeking.
            vob = cell.vob
            localOffset = cell.offset
            let frameIndex = max(0, Int((Double(offsetSeconds) * 29.97).rounded()))
            selectFilter = "select=gte(n\\,\(frameIndex)),"
        } else {
            // Deep seek: jump byte-proportionally inside the chapter's span
            // and take the first decodable frame there.
            let vtsNr = Int(cell.vob.lastPathComponent.dropFirst(4).prefix(2)) ?? 1
            let span = max(cell.globalEnd - cell.globalOffset, 2048)
            let fraction = min(0.98, Double(offsetSeconds) / max(chapterDuration, 1))
            let target = (cell.globalOffset + Int64(fraction * Double(span))) / 2048 * 2048
            guard let located = Self.locate(global: target, videoTS: videoTS, vtsNr: vtsNr) else {
                throw ChapterThumbError.ifoParse("byte seek out of range in chapter \(chapter)")
            }
            vob = located.vob
            localOffset = located.offset
        }

        try? await Self.run(ffmpeg, [
            "-nostdin", "-loglevel", "error",
            "-skip_initial_bytes", String(localOffset),
            "-i", vob.path,
            "-map", "0:v:0",
            "-vf", "\(selectFilter)scale=\(Self.frameWidth):-2",
            "-frames:v", "1", "-q:v", String(Self.frameQuality), "-y", jpg.path,
        ])
        guard FileManager.default.fileExists(atPath: jpg.path) else {
            throw ChapterThumbError.ifoParse("no frame \(offsetSeconds)s into chapter \(chapter)")
        }
        return ChapterThumb(url: jpg, yavg: 0)
    }

    /// Every UNIQUE frame of a slideshow title (photo-gallery discs): decode
    /// the title's span with scene-change detection and dump one jpg per
    /// distinct still into a scratch dir. Slide changes are hard cuts, so a
    /// 0.30 scene threshold separates them; the first frame always counts.
    func slideshowFrames(source: URL, titleIndex: Int, duration: Double) async throws -> [URL] {
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg") else { throw ChapterThumbError.ffmpegMissing }
        let videoTS = try await Self.resolveVideoTS(source: source)
        let cells = try Self.chapterOffsets(videoTS: videoTS, titleIndex: titleIndex)
        guard let first = cells.first else { throw ChapterThumbError.ifoParse("title \(titleIndex) has no cells") }
        let vtsNr = Int(first.vob.lastPathComponent.dropFirst(4).prefix(2)) ?? 1
        var vobPaths: [String] = []
        for k in 1...9 {
            let vob = videoTS.appendingPathComponent(String(format: "VTS_%02d_%d.VOB", vtsNr, k))
            guard FileManager.default.fileExists(atPath: vob.path) else { break }
            vobPaths.append(vob.path)
        }
        guard !vobPaths.isEmpty else { throw ChapterThumbError.noVideoTS }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("slideshow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? await Self.run(ffmpeg, [
            "-nostdin", "-loglevel", "error",
            "-skip_initial_bytes", String(first.globalOffset),
            "-t", String(format: "%.1f", max(duration, 1)),
            "-i", "concat:" + vobPaths.joined(separator: "|"),
            "-map", "0:v:0",
            "-vf", "select=eq(n\\,0)+gt(scene\\,0.30),scale=720:-2",
            "-fps_mode", "vfr",
            "-frames:v", "60",
            "-q:v", String(ImageOptimizer.ffmpegQuality),
            "-y", dir.appendingPathComponent("photo-%02d.jpg").path,
        ])
        let frames = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jpg" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !frames.isEmpty else { throw ChapterThumbError.ifoParse("no distinct frames found in title \(titleIndex)") }
        return frames
    }

    // MARK: - Field cadence (the real 60fps answer)

    /// What the PIXELS say about a title's temporal structure. The MPEG-2
    /// progressive/interlaced header flag lies constantly — discs mastered
    /// "progressive" that carry true field video and vice versa — so the
    /// header is only ever a guess. idet comb-scores decoded frames.
    enum FieldCadence: String {
        case interlaced   // true field video → deinterlace 2x = real 60fps motion
        case telecine     // 3:2 pulldown film → 24p content, bobbing adds nothing
        case progressive  // true progressive → 30fps is all there is

        var fpsClass: String { self == .interlaced ? "60fps" : "30fps" }
    }

    struct FieldCadenceResult {
        let cadence: FieldCadence
        let detail: String
    }

    /// Decode ~500 frames from the byte midpoint of the biggest title set and
    /// let ffmpeg's idet filter classify the actual pixels. No IFO needed —
    /// MPEG program streams resync at any pack header, and the largest VTS
    /// group is the feature. ~15 MB read, a few seconds even over SMB.
    static func probeFieldCadence(source: URL) async throws -> FieldCadenceResult {
        #if DEBUG
        _ = Self.cadenceSelfTest
        #endif
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg") else { throw ChapterThumbError.ffmpegMissing }
        let videoTS = try await resolveVideoTS(source: source)
        var groups: [Int: Int64] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: videoTS, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for file in files {
            let name = file.lastPathComponent.uppercased()
            // VTS_nn_K.VOB with K >= 1 — K=0 is the menu domain.
            guard name.hasPrefix("VTS_"), name.hasSuffix(".VOB"),
                  let nn = Int(name.dropFirst(4).prefix(2)),
                  let k = name.dropFirst(7).first?.wholeNumberValue, k >= 1,
                  let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            else { continue }
            groups[nn, default: 0] += Int64(size)
        }
        guard let feature = groups.max(by: { $0.value < $1.value }),
              let (vob, offset) = locate(global: feature.value / 2 / 2048 * 2048,
                                         videoTS: videoTS, vtsNr: feature.key) else {
            throw ChapterThumbError.noVideoTS
        }
        let stderr = try await runCapturingStderr(ffmpeg, [
            "-nostdin", "-nostats",
            "-skip_initial_bytes", String(offset),
            "-i", vob.path,
            "-map", "0:v:0", "-vf", "idet",
            "-frames:v", "500", "-an", "-f", "null", "-",
        ])
        guard let result = parseIdet(stderr) else {
            throw ChapterThumbError.ifoParse("idet produced no usable detection summary")
        }
        return result
    }

    /// Parse idet's stderr summary. ffmpeg can flush an empty filter
    /// instance alongside the real one, in either order — take the lines
    /// with the biggest frame totals.
    static func parseIdet(_ stderr: String) -> FieldCadenceResult? {
        func best(_ marker: String, _ names: [String]) -> [Int]? {
            var top: (total: Int, values: [Int])?
            for line in stderr.split(separator: "\n") where line.contains(marker) {
                var values: [Int] = []
                for name in names {
                    guard let range = line.range(of: name + ":"),
                          let value = Int(line[range.upperBound...]
                            .trimmingCharacters(in: .whitespaces)
                            .prefix(while: \.isNumber))
                    else { values = []; break }
                    values.append(value)
                }
                guard values.count == names.count else { continue }
                let total = values.reduce(0, +)
                if top == nil || total > top!.total { top = (total, values) }
            }
            return top?.values
        }
        guard let multi = best("Multi frame detection:", ["TFF", "BFF", "Progressive", "Undetermined"]),
              let repeats = best("Repeated Fields:", ["Neither", "Top", "Bottom"]) else { return nil }
        let (tff, bff, prog) = (multi[0], multi[1], multi[2])
        let determined = tff + bff + prog
        guard determined >= 60 else { return nil }
        let repeatTotal = repeats.reduce(0, +)
        let repeatShare = repeatTotal > 0 ? Double(repeats[1] + repeats[2]) / Double(repeatTotal) : 0
        let combShare = Double(tff + bff) / Double(determined)
        // 3:2 pulldown repeats a field on 2 of every 5 frames (40%); measured
        // film discs land ~38%. True video shows ~0%. 25% is the fence.
        // Combed frames past 15% = real field motion worth a 2x deinterlace.
        let cadence: FieldCadence = repeatShare >= 0.25 ? .telecine
            : combShare >= 0.15 ? .interlaced
            : .progressive
        let detail = String(format: "idet: TFF %d, BFF %d, progressive %d, repeated fields %.0f%%",
                            tff, bff, prog, repeatShare * 100)
        return FieldCadenceResult(cadence: cadence, detail: detail)
    }

    private static func runCapturingStderr(_ tool: URL, _ arguments: [String]) async throws -> String {
        let process = Process()
        // Below the UI. These run while somebody is using the window, and
        // an encode or a batch of frame decodes that outranks the main
        // thread is an app that stops responding — which for this library
        // means not being able to close it when someone walks in.
        process.qualityOfService = .utility
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        let reader = pipe.fileHandleForReading
        return try await withCheckedThrowingContinuation { continuation in
            do { try process.run() } catch {
                continuation.resume(throwing: error)
                return
            }
            // Drain WHILE it runs, never after.
            //
            // This used to read inside terminationHandler, on the claim that
            // "-nostats keeps stderr a few KB, safely under the pipe buffer".
            // Measured on VTS_01_4.VOB of a real disc, idet writes **76,134
            // bytes**; the macOS pipe buffer is 65,536. ffmpeg fills the pipe,
            // blocks on write, and therefore never exits — so the handler that
            // would have drained it never runs. A perfect deadlock: the probe
            // sat for an hour on 0.9 s of CPU with the organize batch queued
            // behind it and nothing in the log, because the line that reports
            // is the one after the wait.
            //
            // It is data-dependent — how much idet prints depends on what is
            // in the frames — which is why it wedged some discs and not others
            // and read as "the NAS is slow".
            //
            // readToEnd() blocks and consumes as data arrives, returning at
            // EOF when the child closes its end. Same shape as every other
            // process call in this app; this was the one that got it wrong.
            DispatchQueue.global(qos: .utility).async {
                let data = (try? reader.readToEnd()) ?? Data()
                process.waitUntilExit()
                continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
            }
        }
    }

    #if DEBUG
    /// Pinned to real measured discs: a true-interlaced title (TFF 502/502,
    /// zero repeats — "1 Deck 2 Chairs 5", and "18 and Nautical 34" whose header
    /// CLAIMS progressive), a telecined film title (38% repeated fields —
    /// "Big West Tides 3", hand-labeled 30fps), and ffmpeg's empty-instance
    /// output quirk.
    private static let cadenceSelfTest: Void = {
        let interlaced = """
        [Parsed_idet_0 @ 0x1] Multi frame detection: TFF:     0 BFF:     0 Progressive:     0 Undetermined:     0
        [Parsed_idet_0 @ 0x2] Repeated Fields: Neither:   502 Top:     0 Bottom:     0
        [Parsed_idet_0 @ 0x2] Multi frame detection: TFF:   502 BFF:     0 Progressive:     0 Undetermined:     0
        """
        assert(parseIdet(interlaced)?.cadence == .interlaced)
        let telecine = """
        [Parsed_idet_0 @ 0x2] Repeated Fields: Neither:   310 Top:    95 Bottom:    97
        [Parsed_idet_0 @ 0x2] Multi frame detection: TFF:   502 BFF:     0 Progressive:     0 Undetermined:     0
        """
        assert(parseIdet(telecine)?.cadence == .telecine)
        let progressive = """
        [Parsed_idet_0 @ 0x2] Repeated Fields: Neither:   500 Top:     2 Bottom:     0
        [Parsed_idet_0 @ 0x2] Multi frame detection: TFF:     4 BFF:     1 Progressive:   490 Undetermined:     7
        """
        assert(parseIdet(progressive)?.cadence == .progressive)
        assert(parseIdet("no summary here") == nil)
    }()
    #endif

    // MARK: - Source resolution (mounts kept alive for scrubbing)

    /// ISO mounts are kept for the app's lifetime and reused — repeated
    /// scrub steps must not pay a mount each, and generation + scrubbing
    /// share the same mount. All of them detach when the app quits
    /// (read-only, -nobrowse, so they're invisible and harmless meanwhile).
    private static var liveMounts: [String: URL] = [:]
    private static let liveMountsLock = NSLock()
    private static let detachOnQuit: Void = {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: nil) { _ in
            liveMountsLock.lock()
            let mounts = liveMounts.values
            liveMounts.removeAll()
            liveMountsLock.unlock()
            for mount in mounts {
                let detach = Process()
                detach.qualityOfService = .utility
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mount.path, "-force"]
                detach.standardOutput = FileHandle.nullDevice
                detach.standardError = FileHandle.nullDevice
                try? detach.run()
                detach.waitUntilExit()
            }
        }
    }()

    private static func rememberedMount(for source: URL) -> URL? {
        liveMountsLock.lock()
        defer { liveMountsLock.unlock() }
        return liveMounts[source.path]
    }

    private static func rememberMount(_ mount: URL, for source: URL) {
        liveMountsLock.lock()
        defer { liveMountsLock.unlock() }
        _ = detachOnQuit
        liveMounts[source.path] = mount
    }

    private static func resolveVideoTS(source: URL) async throws -> URL {
        guard source.pathExtension.lowercased() == "iso" else {
            if source.lastPathComponent.uppercased() == "VIDEO_TS" { return source }
            if let found = findVideoTS(under: source) { return found }
            throw ChapterThumbError.noVideoTS
        }
        if let existing = rememberedMount(for: source),
           FileManager.default.fileExists(atPath: existing.path),
           let found = findVideoTS(under: existing) {
            return found
        }
        let mountPoint = try await ISOService().mount(iso: source)
        rememberMount(mountPoint, for: source)
        guard let found = findVideoTS(under: mountPoint) else { throw ChapterThumbError.noVideoTS }
        return found
    }

    // MARK: - IFO parsing

    struct CellRef {
        let chapter: Int
        let vob: URL
        let offset: Int64        // local byte offset within `vob`
        let globalOffset: Int64  // byte offset within the whole title VOB set
        var globalEnd: Int64     // next chapter's start (last: own cell's end)
    }

    /// Chapter → (VOB file, byte offset) via the VMG title table and the VTS
    /// program chain tables. Sector numbers are absolute within the title-set
    /// VOB space (VTS_nn_1…9 concatenated, split at 1 GB boundaries).
    static func chapterOffsets(videoTS: URL, titleIndex: Int) throws -> [CellRef] {
        let key = "\(videoTS.path)#\(titleIndex)"
        offsetLock.lock()
        let hit = offsetCache[key]
        offsetLock.unlock()
        if let hit { return hit }
        let cells = try parseChapterOffsets(videoTS: videoTS, titleIndex: titleIndex)
        offsetLock.lock()
        offsetCache[key] = cells
        offsetLock.unlock()
        return cells
    }

    /// Chapter offsets, remembered per (VIDEO_TS, title).
    ///
    /// The IFO tables cannot change under a mounted disc, and working them out
    /// costs two SMB reads (12 KB + 72 KB here, ~60 ms cold) plus the parse.
    /// `scrubFrame` asks on EVERY arrow press and every timeline click, and a
    /// 12-frame contact sheet asked twelve times — so the tables were being
    /// re-read to answer a question whose answer was already on the stack a
    /// moment earlier. Keyed by the mount path, so an ISO that comes back at a
    /// different mount point simply misses rather than serving another disc.
    private static let offsetLock = NSLock()
    private static var offsetCache: [String: [CellRef]] = [:]

    private static func parseChapterOffsets(videoTS: URL, titleIndex: Int) throws -> [CellRef] {
        let vmg = try ifoData(videoTS.appendingPathComponent("VIDEO_TS.IFO"))
        let tt = try be32(vmg, 0xC4) * 2048
        let titleCount = try be16(vmg, tt)
        guard titleIndex >= 1, titleIndex <= titleCount else {
            throw ChapterThumbError.ifoParse("title \(titleIndex) not in VMG (has \(titleCount))")
        }
        let entry = tt + 8 + (titleIndex - 1) * 12
        let vtsNr = Int(try byte(vmg, entry + 6))
        let ttn = Int(try byte(vmg, entry + 7))

        let ifo = try ifoData(videoTS.appendingPathComponent(String(format: "VTS_%02d_0.IFO", vtsNr)))
        let ptt = try be32(ifo, 0xC8) * 2048
        let pgcit = try be32(ifo, 0xCC) * 2048
        let vtsTitleCount = try be16(ifo, ptt)
        guard ttn >= 1, ttn <= vtsTitleCount else {
            throw ChapterThumbError.ifoParse("ttn \(ttn) not in VTS \(vtsNr)")
        }
        let lastByte = try be32(ifo, ptt + 4)
        let startOff = try be32(ifo, ptt + 8 + 4 * (ttn - 1))
        let endOff = ttn < vtsTitleCount ? try be32(ifo, ptt + 8 + 4 * ttn) : lastByte + 1
        let chapterTotal = max(0, (endOff - startOff) / 4)

        var vobs: [(url: URL, size: Int64)] = []
        for k in 1...9 {
            let url = videoTS.appendingPathComponent(String(format: "VTS_%02d_%d.VOB", vtsNr, k))
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { break }
            vobs.append((url, Int64(size)))
        }
        guard !vobs.isEmpty else { throw ChapterThumbError.noVideoTS }

        var refs: [CellRef] = []
        for i in 0..<chapterTotal {
            let pgcn = try be16(ifo, ptt + startOff + 4 * i)
            let pgn = try be16(ifo, ptt + startOff + 4 * i + 2)
            guard pgcn >= 1 else { continue }
            let pgc = pgcit + (try be32(ifo, pgcit + 8 + 8 * (pgcn - 1) + 4))
            let pmOff = try be16(ifo, pgc + 0xE6)
            let cpOff = try be16(ifo, pgc + 0xE8)
            let cellNr = Int(try byte(ifo, pgc + pmOff + (pgn - 1)))
            guard cellNr >= 1 else { continue }
            let firstSector = try be32(ifo, pgc + cpOff + 24 * (cellNr - 1) + 8)
            let lastSector = try be32(ifo, pgc + cpOff + 24 * (cellNr - 1) + 20)
            let global = Int64(firstSector) * 2048
            var offset = global
            var fileIndex = 0
            while fileIndex < vobs.count - 1, offset >= vobs[fileIndex].size {
                offset -= vobs[fileIndex].size
                fileIndex += 1
            }
            refs.append(CellRef(chapter: i + 1, vob: vobs[fileIndex].url, offset: offset,
                                globalOffset: global, globalEnd: Int64(lastSector + 1) * 2048))
        }
        // A chapter runs to the NEXT chapter's start; only the last one falls
        // back to its own (first) cell's end.
        for i in refs.indices.dropLast() {
            refs[i].globalEnd = refs[i + 1].globalOffset
        }
        return refs
    }

    /// Map a global title-VOB-set byte offset to (file, local offset).
    static func locate(global: Int64, videoTS: URL, vtsNr: Int) -> (vob: URL, offset: Int64)? {
        var remaining = global
        for k in 1...9 {
            let url = videoTS.appendingPathComponent(String(format: "VTS_%02d_%d.VOB", vtsNr, k))
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
            if remaining < Int64(size) { return (url, remaining) }
            remaining -= Int64(size)
        }
        return nil
    }

    /// Count CSS-scrambled sectors in a 1 MB window: MPEG pack start code plus
    /// the PES scrambling-control bits (byte 0x14 & 0x30).
    static func scrambledSectorCount(vob: URL, offset: Int64) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: vob) else { return 0 }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(max(0, offset)))
        guard let data = try? handle.read(upToCount: 1 << 20), data.count >= 2048 else { return 0 }
        var scrambled = 0
        var i = data.startIndex
        while i + 2048 <= data.endIndex {
            if data[i] == 0x00, data[i + 1] == 0x00, data[i + 2] == 0x01, data[i + 3] == 0xBA,
               data[i + 0x14] & 0x30 != 0 {
                scrambled += 1
            }
            i += 2048
        }
        return scrambled
    }

    private static func findVideoTS(under root: URL) -> URL? {
        let direct = root.appendingPathComponent("VIDEO_TS", isDirectory: true)
        if FileManager.default.fileExists(atPath: direct.appendingPathComponent("VIDEO_TS.IFO").path) {
            return direct
        }
        // Loose layout: IFO/VOBs at the root itself.
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("VIDEO_TS.IFO").path) {
            return root
        }
        return nil
    }

    // MARK: - Byte helpers (bounds-checked big-endian reads)

    private static func ifoData(_ url: URL) throws -> Data {
        do { return try Data(contentsOf: url) } catch {
            throw ChapterThumbError.ifoParse("cannot read \(url.lastPathComponent)")
        }
    }

    private static func byte(_ d: Data, _ o: Int) throws -> UInt8 {
        guard o >= 0, o < d.count else { throw ChapterThumbError.ifoParse("offset \(o) out of range") }
        return d[d.startIndex + o]
    }

    private static func be16(_ d: Data, _ o: Int) throws -> Int {
        Int(try byte(d, o)) << 8 | Int(try byte(d, o + 1))
    }

    private static func be32(_ d: Data, _ o: Int) throws -> Int {
        (try be16(d, o)) << 16 | (try be16(d, o + 2))
    }

    // MARK: - Cache (Application Support, keyed by source path + title)

    /// Follow a disc that moved. The cache is keyed by the source's PATH, so
    /// giving a disc its own folder would otherwise orphan every decoded frame
    /// and make the next Scene Ripper open pay for them again — about a tenth
    /// of a second per chapter, off the disc.
    static func relocate(from old: URL, to new: URL, titles: Set<Int>) {
        let fm = FileManager.default
        for title in titles {
            guard let from = cacheDir(source: old, title: title),
                  fm.fileExists(atPath: from.path),
                  let to = cacheDir(source: new, title: title),
                  !fm.fileExists(atPath: to.path) else { continue }
            try? fm.moveItem(at: from, to: to)
        }
    }

    /// Frames live with the disc they were decoded from.
    ///
    /// 85 MB of these sat in Application Support — 5,606 frames off 154 discs,
    /// every one costing a disc read to make. Moving machines, reinstalling, or
    /// running the Docker build threw all of it away and re-read every disc.
    /// They are per-DISC facts, so they belong in the project, which is also
    /// where `ProjectLayout` always said they went.
    ///
    /// The local path stays as a fallback for anything outside a library root,
    /// and `legacyCacheDir` is still READ so nothing already decoded is lost.
    static func cacheDir(source: URL, title: Int) -> URL? {
        // The vault, or nowhere. Never the NAS, never Application Support.
        //
        // These were moved to <project>/Metadata/Assets/ so a decoded disc
        // travelled with its film. Right about durability, wrong about the
        // read: a chip asks for its frame while you scrub, and every one was a
        // round trip. 85 MB of frames over SMB is what made the picker crawl.
        //
        // The vault keeps the durability argument alive — it is one file that
        // can be copied to another machine — without paying network latency to
        // draw a thumbnail. It used to fall back to `legacyCacheDir`, which
        // meant closing the vault silently rebuilt 85 MB of decoded film in
        // the clear. That path is now READ-ONLY, for migration.
        guard let vault = Vault.folder("Chapter Frames") else { return nil }
        let key = "\(discName(of: source))-t\(title)"
        return vault.appendingPathComponent(ProjectLayout.safe(key), isDirectory: true)
    }

    /// Where frames used to be filed, on the library. Still READ, so a disc
    /// decoded during the week they lived there is not decoded again.
    static func projectCacheDir(source: URL, title: Int) -> URL? {
        guard let project = ProjectLayout.projectFolder(containing: source) else { return nil }
        return ProjectLayout.chapterFrames(of: project, disc: discName(of: source), title: title)
    }

    /// Same rule as `DiscScanStore.discName`, so a disc's frames and its scan
    /// are filed under one name.
    private static func discName(of source: URL) -> String {
        source.pathExtension.lowercased() == "iso"
            ? source.deletingPathExtension().lastPathComponent
            : source.lastPathComponent
    }

    /// The old hashed layout — INSIDE the vault now.
    ///
    /// It keys on sha16(path#title) where the current one keys on the disc's
    /// name, so the two cannot be remapped onto each other without every
    /// source path. That is fine: `VaultMigration` moves the whole directory
    /// in with its hashed subfolders intact and this resolver follows it, so
    /// `adoptLegacyFrames` goes on bringing a disc across the first time you
    /// open it — 85 MB of already-decoded film that would otherwise cost 154
    /// disc reads to make again.
    static func legacyCacheDir(source: URL, title: Int) -> URL? {
        guard let root = Vault.folder("Legacy Chapter Frames") else { return nil }
        let key = "\(source.path)#t\(title)"
        let hash = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16)
        return root.appendingPathComponent(String(hash), isDirectory: true)
    }

    /// Drop every memoised directory listing. Called after migration moves the
    /// files out from under the cache — otherwise frames that arrived safely
    /// report as missing.
    static func forgetAll() {
        memoLock.lock()
        memo.removeAll()
        memoLock.unlock()
    }

    /// Bring an already-decoded disc across the first time it is opened.
    ///
    /// One disc, on demand, when you look at it — never a sweep over the whole
    /// library, which is somebody's NAS and not ours to rewrite in bulk. A
    /// move, so the local copy stops taking space the moment it is safe.
    static func adoptLegacyFrames(source: URL, title: Int) {
        let fm = FileManager.default
        guard let destination = cacheDir(source: source, title: title) else { return }
        let existing = (try? fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles])) ?? []
        guard existing.isEmpty else { return }
        // Two old homes to look in, because these frames have moved twice: the
        // original local cache, and the project folder they briefly lived in.
        // Whichever has them, they are not decoded again.
        let candidates = [legacyCacheDir(source: source, title: title),
                          projectCacheDir(source: source, title: title)].compactMap { $0 }
        guard let legacy = candidates.first(where: { $0.standardizedFileURL != destination.standardizedFileURL
                && ((try? fm.contentsOfDirectory(atPath: $0.path))?.isEmpty == false) }),
              let old = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles]),
              !old.isEmpty
        else { return }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for file in old {
            try? fm.moveItem(at: file, to: destination.appendingPathComponent(file.lastPathComponent))
        }
        try? fm.removeItem(at: legacy)
    }

    /// Empty the directory when it was written at a different frame size or
    /// quality, so the next open re-decodes instead of serving stale frames.
    ///
    /// The whole directory, not just the indexed frames: scrub frames
    /// (`chNN_oS.jpg`) are found by filename and never appear in the index, so
    /// leaving them would mean a sharp poster and a soft scrub of the same
    /// chapter. ~0.1 s per chapter to rebuild, and it is App Support — a
    /// disposable accelerator, the same as the library cache (ADR 0001).
    private static func wipeIfStale(dir: URL) {
        let stamp = dir.appendingPathComponent("frame-version.txt")
        let found = (try? String(contentsOf: stamp, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard found != cacheVersion else { return }
        forget(dir: dir)
        let fm = FileManager.default
        // Nothing there yet is the common case on a fresh disc: stamp it and
        // go, rather than reporting every unvisited title as stale forever.
        for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: file)
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? String(cacheVersion).write(to: stamp, atomically: true, encoding: .utf8)
    }

    private static func loadCache(dir: URL) -> [Int: ChapterThumb] {
        wipeIfStale(dir: dir)
        let index = dir.appendingPathComponent("darkness.json")
        guard let data = try? Data(contentsOf: index),
              let map = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        var out: [Int: ChapterThumb] = [:]
        for (key, yavg) in map {
            guard let chapter = Int(key) else { continue }
            let jpg = dir.appendingPathComponent(String(format: "ch%02d.jpg", chapter))
            guard FileManager.default.fileExists(atPath: jpg.path) else { continue }
            out[chapter] = ChapterThumb(url: jpg, yavg: yavg)
        }
        return out
    }

    private static func saveCache(dir: URL, thumbs: [Int: ChapterThumb]) {
        forget(dir: dir)
        let map = thumbs.reduce(into: [String: Double]()) { $0[String($1.key)] = $1.value.yavg }
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: dir.appendingPathComponent("darkness.json"), options: .atomic)
        }
    }

    private static func parseYAVG(_ meta: URL) -> Double? {
        guard let text = try? String(contentsOf: meta, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.contains("YAVG=") {
            if let value = line.split(separator: "=").last.flatMap({ Double($0) }) {
                return value
            }
        }
        return nil
    }

    private static func run(_ tool: URL, _ arguments: [String]) async throws {
        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}
