import Foundation

// HandBrakeService: Drives HandBrakeCLI to rip DVD ISOs directly.
//
// Why HandBrakeCLI instead of ffmpeg for the DVD stage:
// - Reads the original (CSS-encrypted) ISO in place, decrypting on the fly via
//   libdvdread/libdvdcss — no mounting, no decrypted intermediate files on disk.
// - Imports the user's own HandBrake preset (UserPresets.json), so the encode is
//   bit-identical to what the HandBrake GUI produces — zero parameter translation.
// - Writes DVD chapter markers into the output MP4 (-m), which the scene marker
//   editor later reads back via ffprobe for chapter-based lossless exports.

enum HandBrakeError: LocalizedError {
    case binaryNotFound
    case scanFailed(String)
    case presetFileMissing(String)
    case encodeFailed(Int32, String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            "HandBrakeCLI not found — install with: brew install handbrake"
        case .scanFailed(let detail):
            "DVD scan failed: \(detail)"
        case .presetFileMissing(let path):
            "HandBrake preset file not found at \(path)"
        case .encodeFailed(let code, let detail):
            "HandBrakeCLI exited with code \(code): \(detail)"
        case .cancelled:
            "Encode was cancelled"
        }
    }
}

struct HandBrakeChapter {
    let index: Int          // 1-based chapter number
    let startTime: Double   // seconds from title start
    let duration: Double
    let name: String?
}

struct HandBrakeTitle {
    let index: Int          // HandBrake title index (use with -t)
    let duration: Double    // seconds
    let chapters: [HandBrakeChapter]
}

struct HandBrakeScanResult {
    let titles: [HandBrakeTitle]
    let mainFeature: Int    // title index of the main feature (-1 if unknown)
    /// MediaInfo-style top-line facts (resolution, fps, interlace, audio) as
    /// markdown — written to the project as disc-info.md after a scan.
    /// Transient: not restored from the library cache (the file persists it).
    var discInfo: String = ""
    /// Per-title Feature/Extra/Junk. Only HUMAN choices are kept here — the
    /// app's own proposal is recomputed on read (see `effectiveRoles` in
    /// DiscScanStore), so improving the rules improves every existing project.
    var roles: [Int: TitleRoleChoice] = [:]

    /// Did HandBrake fail to break this disc into titles?
    ///
    /// Measured on The Lantern 17: its ISO scans as ONE title of 11163 s with a
    /// single chapter, while the byte-identical VIDEO_TS beside it scans as 16
    /// titles, the feature carrying 41 chapters. 11163 s is very close to the
    /// sum of all 16 — libdvdread could not parse the IFOs and handed back the
    /// whole disc as one continuous stream.
    ///
    /// The disc is fine; makemkvcon rips it. But a scan like this cannot be
    /// marked up — there are no chapters to put boundaries between — and
    /// nothing said so, which left the Scene Ripper looking broken.
    ///
    /// A real single-chapter title exists (a short trailer, a menu loop), so
    /// length is what separates the two: no DVD holds a genuine 20-minute
    /// title with one chapter and nothing else on the disc.
    var looksCollapsed: Bool {
        guard titles.count == 1, let only = titles.first else { return false }
        return only.chapters.count <= 1 && only.duration >= 1200
    }

    #if DEBUG
    /// Pinned to the two measured scans of the same physical disc.
    static let collapseSelfTest: Void = {
        func result(_ titles: [(Double, Int)]) -> HandBrakeScanResult {
            HandBrakeScanResult(
                titles: titles.enumerated().map { index, t in
                    HandBrakeTitle(index: index + 1, duration: t.0,
                                   chapters: (0..<t.1).map {
                                       HandBrakeChapter(index: $0 + 1, startTime: 0,
                                                        duration: t.0 / Double(max(t.1, 1)), name: nil)
                                   })
                },
                mainFeature: 1)
        }
        // The Lantern 17's ISO, measured: one title, 11163 s, one chapter.
        assert(result([(11163, 1)]).looksCollapsed)
        // The same disc's VIDEO_TS, measured: 16 titles, feature has 41.
        assert(!result([(7397, 41), (642, 5), (143, 1)]).looksCollapsed)
        // A short single-chapter title is a real thing — a trailer, a menu
        // loop — and must not be called a failed scan.
        assert(!result([(143, 1)]).looksCollapsed)
        assert(!result([(1199, 1)]).looksCollapsed, "under the length floor")
        // A long single title WITH chapters parsed fine.
        assert(!result([(11163, 20)]).looksCollapsed)
        assert(!result([]).looksCollapsed)
    }()
    #endif
}

actor HandBrakeService {
    private let cliURL: URL

    init() throws {
        let searchPaths = [
            "/opt/homebrew/bin/HandBrakeCLI",
            "/usr/local/bin/HandBrakeCLI",
        ]
        guard let path = searchPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw HandBrakeError.binaryNotFound
        }
        self.cliURL = URL(fileURLWithPath: path)
    }

    // MARK: - Scan

    /// Scan an ISO (or VIDEO_TS folder) for all titles and their chapters.
    func scan(input: URL) async throws -> HandBrakeScanResult {
        let args = ["--json", "-i", input.path, "--scan", "-t", "0"]
        let (stdout, stderr, status) = try await run(arguments: args)

        // Scan-only runs exit 0; the JSON title set is printed to stdout after
        // the marker line. Everything else on stdout (Version/Progress blocks)
        // precedes it, so take the block following the *last* marker.
        guard let markerRange = stdout.range(of: "JSON Title Set:", options: .backwards) else {
            let tail = stderr.suffix(500)
            throw HandBrakeError.scanFailed(status == 0 ? "no titles found" : String(tail))
        }
        let jsonString = String(stdout[markerRange.upperBound...])
        guard let data = jsonString.data(using: .utf8) else {
            throw HandBrakeError.scanFailed("unreadable scan output")
        }

        let titleSet = try JSONDecoder().decode(TitleSet.self, from: data)
        let titles = titleSet.TitleList.map { title in
            var offset = 0.0
            var chapters: [HandBrakeChapter] = []
            for (i, ch) in (title.ChapterList ?? []).enumerated() {
                chapters.append(HandBrakeChapter(
                    index: i + 1,
                    startTime: offset,
                    duration: ch.Duration.totalSeconds,
                    name: ch.Name
                ))
                offset += ch.Duration.totalSeconds
            }
            return HandBrakeTitle(index: title.Index, duration: title.Duration.totalSeconds, chapters: chapters)
        }
        return HandBrakeScanResult(
            titles: titles,
            mainFeature: titleSet.MainFeature ?? -1,
            discInfo: Self.discInfoMarkdown(titleSet, input: input)
        )
    }

    /// Top-line technical facts per title, MediaInfo-style — the archive
    /// record for AI-upscaling decisions (resolution, PAR/display size,
    /// exact fps, interlace, crop, audio streams). Deliberately no
    /// transport-level noise.
    static func discInfoMarkdown(_ titleSet: TitleSet, input: URL) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        var lines = [
            "# Disc Info — \(input.deletingPathExtension().lastPathComponent)",
            "",
            "- Source: \(input.lastPathComponent)",
            "- Scanned: \(df.string(from: Date())) (HandBrake)",
        ]
        // Top-line summary: titles grouped by fps + scan type (audio ignored).
        var comboOrder: [String] = []
        var comboCounts: [String: Int] = [:]
        for title in titleSet.TitleList {
            var parts: [String] = []
            if let rate = title.FrameRate, rate.Den > 0 {
                parts.append(String(format: "%.3f fps", Double(rate.Num) / Double(rate.Den)))
            }
            if let interlaced = title.InterlaceDetected {
                parts.append(interlaced ? "interlaced" : "progressive")
            }
            let key = parts.isEmpty ? "unknown" : parts.joined(separator: ", ")
            if comboCounts[key] == nil { comboOrder.append(key) }
            comboCounts[key, default: 0] += 1
        }
        let total = titleSet.TitleList.count
        if comboOrder.count == 1, let only = comboOrder.first {
            lines.append("- Summary: \(total) title\(total == 1 ? "" : "s"), \(only)")
        } else if !comboOrder.isEmpty {
            let parts = comboOrder.map { "\(comboCounts[$0] ?? 0) × \($0)" }
            lines.append("- Summary: \(total) titles: \(parts.joined(separator: "; "))")
        }
        for title in titleSet.TitleList {
            let secs = Int(title.Duration.totalSeconds)
            let duration = secs >= 3600
                ? String(format: "%d:%02d:%02d", secs / 3600, (secs % 3600) / 60, secs % 60)
                : String(format: "%d:%02d", secs / 60, secs % 60)
            let isMain = title.Index == titleSet.MainFeature
            lines += ["", "## Title \(title.Index)\(isMain ? " (main)" : "") — \(duration)"]

            var video: [String] = []
            if let codec = title.VideoCodec { video.append(codec) }
            if let g = title.Geometry {
                var geo = "\(g.Width)×\(g.Height)"
                if let par = g.PAR, par.Num != par.Den, par.Den > 0 {
                    let displayWidth = Int((Double(g.Width) * Double(par.Num) / Double(par.Den)).rounded())
                    geo += " (PAR \(par.Num):\(par.Den) → \(displayWidth)×\(g.Height) display)"
                }
                video.append(geo)
            }
            if let rate = title.FrameRate, rate.Den > 0 {
                video.append(String(format: "%.3f fps", Double(rate.Num) / Double(rate.Den)))
            }
            if let interlaced = title.InterlaceDetected {
                video.append(interlaced ? "interlaced" : "progressive")
            }
            if !video.isEmpty { lines.append("- Video: \(video.joined(separator: ", "))") }
            if let crop = title.Crop, crop.count == 4, crop != [0, 0, 0, 0] {
                lines.append("- Crop (T/B/L/R): \(crop.map(String.init).joined(separator: "/"))")
            }
            lines.append("- Chapters: \(title.ChapterList?.count ?? 0)")
            for (i, audio) in (title.AudioList ?? []).enumerated() {
                if let description = audio.Description {
                    lines.append("- Audio \(i + 1): \(description)")
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Encode

    /// Encode one title using an imported HandBrake preset. Chapter markers (-m)
    /// are written into the MP4. Progress is parsed from HandBrakeCLI's
    /// "Encoding: task N of M, 12.34 %" stdout lines.
    func encode(
        input: URL,
        titleIndex: Int,
        presetFile: URL,
        presetName: String,
        output: URL,
        chapters: ClosedRange<Int>? = nil,
        crop: SceneCrop? = nil,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: presetFile.path) else {
            throw HandBrakeError.presetFileMissing(presetFile.path)
        }

        var args = [
            "--preset-import-file", presetFile.path,
            "-Z", presetName,
            "-i", input.path,
            "-t", "\(titleIndex)",
            "-m",
            // The user's preset runs verbatim (x264 RF 18 — H.264 chosen
            // deliberately for low-res archival) with two corrections:
            // CFR: the preset's PFR mode drops single frames wherever comb-detect
            // calls a frame progressive → visible stutter every few seconds.
            // Single pass: multi-pass is moot in constant-quality mode.
            "--cfr",
            "--no-multi-pass",
        ]
        if let chapters {
            // Rip only this chapter range — a scene group in one direct encode.
            args += ["--chapters", "\(chapters.lowerBound)-\(chapters.upperBound)"]
        }
        if let argument = crop?.handBrakeArgument {
            // A crop chosen by eye has to reach the encoder or it was never
            // real. `--crop` overrides whatever the preset says, and
            // `--no-loose-crop` stops HandBrake rounding the result out to a
            // "nicer" size — which would put a sliver of the black bar back.
            args += ["--crop", argument, "--no-loose-crop"]
        }
        if AppSettings.shared.fastDeinterlace {
            // Override the preset's eedi2bob decomb with bwdif bob. EEDI2 is
            // ~10x slower (compute-bound, ~0.2x realtime) for a small sharpness
            // gain; bwdif bob gives clean 59.94fps at many times the speed.
            args += ["--bwdif=bob"]
        }
        let encoder = AppSettings.shared.videoEncoderOverride
        if !encoder.isEmpty {
            // e.g. vt_h264 — VideoToolbox hardware encode on Apple Silicon.
            args += ["-e", encoder]
        }
        args += ["-o", output.path]

        let (_, stderr, status) = try await run(arguments: args) { chunk in
            // Progress lines are \r-terminated: "Encoding: task 1 of 1, 45.23 % (...)"
            if let match = chunk.range(of: #"(\d+\.\d+) %"#, options: [.regularExpression, .backwards]) {
                let pct = Double(chunk[match].dropLast(2).trimmingCharacters(in: .whitespaces)) ?? 0
                onProgress(min(pct / 100.0, 1.0))
            }
        }

        if status != 0 {
            if Task.isCancelled { throw HandBrakeError.cancelled }
            throw HandBrakeError.encodeFailed(status, String(stderr.suffix(800)))
        }
    }

    // MARK: - Process running

    /// Run HandBrakeCLI, streaming stdout chunks to `onStdout`. Both pipes are
    /// drained via readability handlers — HandBrake's scan/encode logs on stderr
    /// easily exceed the 64KB pipe buffer and would deadlock a read-to-end approach.
    private func run(
        arguments: [String],
        onStdout: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, status: Int32) {
        try Task.checkCancellation()

        let process = Process()
        if AppSettings.shared.lowPriorityEncoding {
            // nice keeps HandBrake below interactive work in scheduling; .utility QoS
            // additionally biases it away from performance cores under load.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
            process.arguments = ["-n", "15", cliURL.path] + arguments
            process.qualityOfService = .utility
        } else {
            process.executableURL = cliURL
            process.arguments = arguments
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let collector = OutputCollector()

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            collector.appendStdout(chunk)
            onStdout?(chunk)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            collector.appendStderr(chunk)
        }

        try process.run()
        // Reachable for Pause while it runs; released the moment it isn't, so
        // a stale handle can never signal a recycled pid.
        RunningTool.adopt(process)
        defer { RunningTool.adopt(nil) }

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { _ in continuation.resume() }
            }
        } onCancel: {
            // SIGINT = HandBrake's graceful stop: it finishes muxing (moov atom)
            // so the partial MP4 stays playable for quality checks. Escalate to
            // SIGTERM only if it hangs.
            process.interrupt()
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                if process.isRunning { process.terminate() }
            }
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        // Drain anything left in the pipes after termination
        if let rest = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) {
            collector.appendStdout(rest)
        }
        if let rest = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) {
            collector.appendStderr(rest)
        }

        if Task.isCancelled { throw HandBrakeError.cancelled }
        return (collector.stdout, collector.stderr, process.terminationStatus)
    }

    // MARK: - Scan JSON model

    struct TitleSet: Codable {
        let MainFeature: Int?
        let TitleList: [Title]

        struct Title: Codable {
            let Index: Int
            let Duration: Duration
            let ChapterList: [Chapter]?
            // Top-line technical facts for disc-info.md (all optional —
            // tolerant of HandBrake JSON evolution).
            let VideoCodec: String?
            let InterlaceDetected: Bool?
            let Geometry: Geometry?
            let FrameRate: Rate?
            let Crop: [Int]?
            let AudioList: [Audio]?
        }

        struct Geometry: Codable {
            let Width: Int
            let Height: Int
            let PAR: Rate?
        }

        struct Rate: Codable {
            let Num: Int
            let Den: Int
        }

        struct Audio: Codable {
            let Description: String?
        }

        struct Chapter: Codable {
            let Name: String?
            let Duration: Duration
        }

        struct Duration: Codable {
            let Hours: Int
            let Minutes: Int
            let Seconds: Int
            var totalSeconds: Double { Double(Hours * 3600 + Minutes * 60 + Seconds) }
        }
    }
}

/// Thread-safe accumulation of pipe output (readability handlers fire on a
/// dispatch queue). Shared by HandBrakeService and MakeMKVService.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _stdout = ""
    private var _stderr = ""

    func appendStdout(_ s: String) { lock.lock(); _stdout += s; lock.unlock() }
    func appendStderr(_ s: String) { lock.lock(); _stderr += s; lock.unlock() }
    var stdout: String { lock.lock(); defer { lock.unlock() }; return _stdout }
    var stderr: String { lock.lock(); defer { lock.unlock() }; return _stderr }
}

// MARK: - Disc summary
// The one line worth keeping out of the old disc-info.md. Both parsers read
// the markdown HandBrakeService already builds, so there is a single source
// of truth for the format.
extension HandBrakeService {
    /// "12 titles — 1 × 29.970 fps, interlaced; 11 × 29.970 fps, progressive"
    static func summaryLine(from discInfo: String) -> String? {
        for line in discInfo.components(separatedBy: "\n") where line.hasPrefix("- Summary: ") {
            return String(line.dropFirst("- Summary: ".count))
        }
        return nil
    }

    /// The main title's fps + scan type — "29.970 fps, interlaced".
    static func mainTitleVideo(from discInfo: String) -> String? {
        var inMain = false
        for line in discInfo.components(separatedBy: "\n") {
            if line.hasPrefix("## Title ") {
                inMain = line.contains("(main)")
            } else if inMain, line.hasPrefix("- Video: ") {
                let tail = String(line.dropFirst("- Video: ".count))
                    .components(separatedBy: ", ")
                    .filter { $0.hasSuffix("fps") || $0 == "interlaced" || $0 == "progressive" }
                return tail.isEmpty ? nil : tail.joined(separator: ", ")
            }
        }
        return nil
    }
}
