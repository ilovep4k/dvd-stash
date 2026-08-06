import Foundation

// MakeMKVService: Drives makemkvcon (MakeMKV's CLI) to rip one DVD title to a
// lossless MKV — decrypts CSS on the fly and remuxes without transcoding, so a
// full title takes minutes (disc-read bound), not hours. Chapter groups are
// then cut from that single MKV with ffmpeg -c copy (see runChapterRip); the
// disc is read exactly once no matter how many scene groups the user makes.
//
// makemkvcon "robot" output (-r) is line-oriented CSV:
//   TCOUNT:3                       number of titles
//   TINFO:<id>,8,0,"8"             attr 8  = chapter count
//   TINFO:<id>,9,0,"2:19:10"       attr 9  = duration
//   TINFO:<id>,27,0,"A1-02.mkv"    attr 27 = output filename
//   PRGV:current,total,65536       progress (total/max = overall fraction)
// Verified against a real library ISO (2026-07-31).

enum MakeMKVError: LocalizedError {
    case binaryNotFound
    case infoFailed(String)
    case ripFailed(String)
    case noOutputProduced
    case cancelled

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            "makemkvcon not found — install MakeMKV.app (free for DVDs) from makemkv.com"
        case .infoFailed(let detail):
            "MakeMKV disc scan failed: \(detail)"
        case .ripFailed(let detail):
            "MakeMKV rip failed: \(detail)"
        case .noOutputProduced:
            "MakeMKV reported success but produced no MKV file"
        case .cancelled:
            "Rip was cancelled"
        }
    }
}

struct MakeMKVTitle {
    let id: Int                 // makemkvcon title id (0-based, its own ordering)
    let duration: Double        // seconds
    let chapterCount: Int
    let outputFileName: String? // attr 27, e.g. "A1-02.mkv"
}

actor MakeMKVService {
    private let conURL: URL

    init() throws {
        let searchPaths = [
            "/Applications/MakeMKV.app/Contents/MacOS/makemkvcon",
            "/opt/homebrew/bin/makemkvcon",
            "/usr/local/bin/makemkvcon",
        ]
        guard let path = searchPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw MakeMKVError.binaryNotFound
        }
        self.conURL = URL(fileURLWithPath: path)
    }

    /// makemkvcon source spec: ISO files via `iso:`, DVD folders via `file:`.
    ///
    /// `file:` wants the folder that CONTAINS a `VIDEO_TS` directory — that is
    /// the structure it looks for, and it will not read a folder of loose
    /// VTS files however complete they are. This library has such folders
    /// (`Source/VIDEO_TS.IFO` with no VIDEO_TS anywhere), and on those
    /// makemkvcon fell all the way back to looking for an optical drive and
    /// reported "The program can't find any usable optical drives" — an error
    /// about hardware, for a folder-shaped problem, which is why it read as
    /// "MakeMKV is broken" rather than "point me somewhere else".
    ///
    /// So give it the shape it wants: a temp directory whose `VIDEO_TS` is a
    /// SYMLINK to the real folder. Nothing is copied and nothing in the
    /// library is touched — a 7 GB disc costs one symlink.
    static func sourceSpec(for url: URL) -> String {
        if url.pathExtension.lowercased() == "iso" { return "iso:\(url.path)" }
        let fm = FileManager.default
        let looseVideoTS = url.lastPathComponent.uppercased() != "VIDEO_TS"
            && !fm.fileExists(atPath: url.appendingPathComponent("VIDEO_TS").path)
            && fm.fileExists(atPath: url.appendingPathComponent("VIDEO_TS.IFO").path)
        guard looseVideoTS, let shim = videoTSShim(for: url) else {
            return "file:\(url.path)"
        }
        return "file:\(shim.path)"
    }

    /// A directory containing `VIDEO_TS` → `url`. Keyed by the source path so
    /// repeat rips of the same disc reuse it, and rebuilt if it has gone.
    private static func videoTSShim(for url: URL) -> URL? {
        let fm = FileManager.default
        let key = String(abs(url.standardizedFileURL.path.hashValue), radix: 36)
        let root = fm.temporaryDirectory.appendingPathComponent("dvd2mp4-vts/\(key)",
                                                                isDirectory: true)
        let link = root.appendingPathComponent("VIDEO_TS")
        // A stale link (temp swept, or the disc moved) is replaced, not trusted.
        if let existing = try? fm.destinationOfSymbolicLink(atPath: link.path),
           existing == url.standardizedFileURL.path {
            return root
        }
        try? fm.removeItem(at: link)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: link, withDestinationURL: url.standardizedFileURL)
        } catch {
            return nil
        }
        return root
    }

    // MARK: - Info

    /// List all titles on the disc. makemkvcon's title ids do NOT match
    /// HandBrake's title indexes — match by duration + chapter count instead
    /// (see matchTitle).
    func info(input: URL) async throws -> [MakeMKVTitle] {
        let args = ["-r", "--minlength=0", "--cache=1", "info", Self.sourceSpec(for: input)]
        let (stdout, _, status) = try await run(arguments: args)
        let titles = Self.parseInfo(stdout)
        guard !titles.isEmpty else {
            throw MakeMKVError.infoFailed(status == 0 ? "no titles found" : Self.lastMessage(in: stdout) ?? "exit \(status)")
        }
        return titles
    }

    static func parseInfo(_ output: String) -> [MakeMKVTitle] {
        // TINFO:<titleId>,<attrId>,<code>,"<value>"
        var chapters: [Int: Int] = [:]
        var durations: [Int: Double] = [:]
        var fileNames: [Int: String] = [:]
        for line in output.split(separator: "\n") {
            guard line.hasPrefix("TINFO:") else { continue }
            let body = line.dropFirst("TINFO:".count)
            let parts = body.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4,
                  let id = Int(parts[0]), let attr = Int(parts[1]) else { continue }
            let value = parts[3].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            switch attr {
            case 8: chapters[id] = Int(value) ?? 0
            case 9: durations[id] = Self.parseDuration(value)
            case 27: fileNames[id] = value
            default: break
            }
        }
        return durations.keys.sorted().map { id in
            MakeMKVTitle(
                id: id,
                duration: durations[id] ?? 0,
                chapterCount: chapters[id] ?? 0,
                outputFileName: fileNames[id]
            )
        }
    }

    /// Find the makemkvcon title matching a HandBrake-scanned title. Chapter
    /// count must agree; duration may differ by a few seconds between the two
    /// scanners' rounding. Falls back to nearest duration if chapter counts
    /// never line up.
    static func matchTitle(_ titles: [MakeMKVTitle], duration: Double, chapterCount: Int) -> MakeMKVTitle? {
        let byChapters = titles.filter { $0.chapterCount == chapterCount }
        let pool = byChapters.isEmpty ? titles : byChapters
        return pool.min { abs($0.duration - duration) < abs($1.duration - duration) }
    }

    /// Why this match deserves a second look — or nil when it doesn't.
    ///
    /// The two scanners genuinely disagree about how long a title is. Measured
    /// on The Lantern 17: HandBrake 7397 s, MakeMKV 7377 s for the same
    /// 41-chapter main title — 0.27%, from counting the disc's trailing cells
    /// differently. A flat ±5 s rule called that a problem and sent someone to
    /// re-check a rip that was correct, which is worse than saying nothing at
    /// all: a warning that cries wolf is a warning nobody reads.
    ///
    /// What actually indicates the WRONG title is the chapter count, which
    /// both tools read straight out of the IFO and neither one derives.
    static func matchWarning(_ title: MakeMKVTitle, duration: Double,
                             chapterCount: Int) -> String? {
        if title.chapterCount != chapterCount {
            return "chapter counts differ — HandBrake \(chapterCount), MakeMKV \(title.chapterCount)"
        }
        // 1% of the title, floored so a 20 s extra isn't judged on 0.2 s.
        let drift = abs(title.duration - duration)
        guard drift > max(30, duration * 0.01) else { return nil }
        return "durations differ by \(Int(drift))s — HandBrake \(Int(duration))s,"
            + " MakeMKV \(Int(title.duration))s"
    }

    private static func parseDuration(_ value: String) -> Double {
        // "2:19:10" or "1:40"
        let parts = value.split(separator: ":").compactMap { Double($0) }
        return parts.reversed().enumerated().reduce(0.0) { $0 + $1.element * pow(60, Double($1.offset)) }
    }

    private static func lastMessage(in output: String) -> String? {
        // MSG:code,flags,count,"formatted message",...
        for line in output.split(separator: "\n").reversed() where line.hasPrefix("MSG:") {
            let fields = line.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
            if fields.count == 4, let msg = fields[3].split(separator: "\"").first(where: { !$0.isEmpty }) {
                return String(msg)
            }
        }
        return nil
    }

    // MARK: - Rip

    /// Rip one title to `destination` (an empty temp directory). Returns the
    /// produced MKV. Success requires an actual output file of plausible size —
    /// same convention as the HandBrake pipeline: never trust the exit code alone.
    func rip(
        input: URL,
        titleID: Int,
        to destination: URL,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let args = [
            "-r", "--minlength=0", "--progress=-same",
            "mkv", Self.sourceSpec(for: input), "\(titleID)", destination.path,
        ]
        let (stdout, stderr, status) = try await run(arguments: args) { chunk in
            // PRGV:current,total,max — total/max is the whole-operation fraction.
            for line in chunk.split(separator: "\n").reversed() where line.hasPrefix("PRGV:") {
                let nums = line.dropFirst("PRGV:".count).split(separator: ",").compactMap { Double($0) }
                if nums.count == 3, nums[2] > 0 {
                    onProgress(min(nums[1] / nums[2], 1.0))
                    break
                }
            }
        }

        if Task.isCancelled { throw MakeMKVError.cancelled }

        let produced = (try? FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: [.fileSizeKey]))?
            .filter { $0.pathExtension.lowercased() == "mkv" } ?? []
        let sized = produced.compactMap { url -> (URL, Int)? in
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
            return (url, size)
        }
        guard let (mkv, size) = sized.max(by: { $0.1 < $1.1 }), size > 1_000_000 else {
            let detail = Self.lastMessage(in: stdout) ?? String(stderr.suffix(300))
            throw status == 0 ? MakeMKVError.noOutputProduced : MakeMKVError.ripFailed(detail)
        }
        if status != 0 {
            throw MakeMKVError.ripFailed(Self.lastMessage(in: stdout) ?? "exit \(status)")
        }
        return mkv
    }

    // MARK: - Process running

    /// Same drain-both-pipes pattern as HandBrakeService.run — robot output is
    /// chatty enough to overflow a 64KB pipe buffer on a long rip.
    private func run(
        arguments: [String],
        onStdout: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, status: Int32) {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = conURL
        process.arguments = arguments
        process.qualityOfService = .utility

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
        // Same reason as the encode: a disc pass is the other long job, and
        // pausing it frees the NAS without giving up the read so far.
        RunningTool.adopt(process)
        defer { RunningTool.adopt(nil) }

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { _ in continuation.resume() }
            }
        } onCancel: {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                if process.isRunning { process.terminate() }
            }
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if let rest = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) {
            collector.appendStdout(rest)
        }
        if let rest = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) {
            collector.appendStderr(rest)
        }

        if Task.isCancelled { throw MakeMKVError.cancelled }
        return (collector.stdout, collector.stderr, process.terminationStatus)
    }
}

#if DEBUG
extension MakeMKVService {
    /// Pinned to measured discs, because the old ±5 s rule was pinned to
    /// nothing and warned about a correct rip.
    static let selfTest: Void = {
        let voyeur = MakeMKVTitle(id: 0, duration: 7377, chapterCount: 41, outputFileName: nil)
        // The Lantern 17, measured: 20 s apart, same 41 chapters, right title.
        assert(matchWarning(voyeur, duration: 7397, chapterCount: 41) == nil)
        // The chapter count is the field that says "wrong title".
        assert(matchWarning(voyeur, duration: 7397, chapterCount: 12) != nil)
        // Far enough apart to be a different title even with chapters agreeing.
        assert(matchWarning(voyeur, duration: 3000, chapterCount: 41) != nil)
        // Short titles are judged on the floor, not on 1% of nothing.
        let extra = MakeMKVTitle(id: 3, duration: 300, chapterCount: 2, outputFileName: nil)
        assert(matchWarning(extra, duration: 310, chapterCount: 2) == nil)
        assert(matchWarning(extra, duration: 400, chapterCount: 2) != nil)

        // Matching still prefers the title whose chapter count agrees, even
        // when another title's duration is closer — which is exactly the shape
        // of a HandBrake ISO scan that collapsed the disc into one title.
        let collapsed = MakeMKVTitle(id: 9, duration: 7390, chapterCount: 1, outputFileName: nil)
        assert(matchTitle([collapsed, voyeur], duration: 7397, chapterCount: 41)?.id == 0)
    }()
}
#endif
