import Foundation

enum FFmpegError: LocalizedError {
    case binaryNotFound(String)
    case processFailed(Int32, String)
    case invalidOutput
    case cancelled

    var errorDescription: String? {
        switch self {
        case .binaryNotFound(let name):
            "Could not find \(name) in app bundle"
        case .processFailed(let code, let stderr):
            "Process exited with code \(code): \(stderr)"
        case .invalidOutput:
            "Could not parse process output"
        case .cancelled:
            "Process was cancelled"
        }
    }
}

struct ProbeResult: Codable {
    let format: FormatInfo
    let streams: [StreamInfo]?

    struct FormatInfo: Codable {
        let filename: String?
        let duration: String?
        let size: String?
        let formatName: String?
        let formatLongName: String?

        enum CodingKeys: String, CodingKey {
            case filename, duration, size
            case formatName = "format_name"
            case formatLongName = "format_long_name"
        }

        var durationSeconds: Double {
            Double(duration ?? "0") ?? 0
        }
    }

    struct StreamInfo: Codable {
        let codecType: String?
        let codecName: String?
        let width: Int?
        let height: Int?
        let rFrameRate: String?
        let fieldOrder: String?
        let index: Int?
        let channels: Int?
        let sampleRate: String?

        enum CodingKeys: String, CodingKey {
            case codecType = "codec_type"
            case codecName = "codec_name"
            case width, height
            case rFrameRate = "r_frame_rate"
            case fieldOrder = "field_order"
            case index, channels
            case sampleRate = "sample_rate"
        }
    }
}

/// An embedded chapter read from a video container
struct ChapterInfo: Sendable {
    let start: Double
    let end: Double
    let title: String?
}

struct BlackFrame {
    let start: Double
    let end: Double
    let duration: Double
}

struct SilentSection {
    let start: Double
    let end: Double
    let duration: Double
}

/// Combined result of black frame + silence detection
struct SceneBreakDetection {
    let blackFrames: [BlackFrame]
    let silentSections: [SilentSection]
}

actor FFmpegService {
    private let ffmpegURL: URL
    private let ffprobeURL: URL
    private let vspipeURL: URL?

    init() throws {
        // Bundle resources → Homebrew/system paths, exactly as documented.
        // Xcode builds without Resources/Binaries/ have no bundled copy, so
        // the PATH fallback is what actually runs on most dev machines.
        guard let ffmpeg = Bundle.main.url(forResource: "ffmpeg", withExtension: nil) ?? Self.findInPath("ffmpeg") else {
            throw FFmpegError.binaryNotFound("ffmpeg")
        }
        guard let ffprobe = Bundle.main.url(forResource: "ffprobe", withExtension: nil) ?? Self.findInPath("ffprobe") else {
            throw FFmpegError.binaryNotFound("ffprobe")
        }
        self.ffmpegURL = ffmpeg
        self.ffprobeURL = ffprobe
        self.vspipeURL = Bundle.main.url(forResource: "vspipe", withExtension: nil)
            ?? Self.findInPath("vspipe")
    }

    /// Fallback initializer using system PATH (for development without bundled binaries)
    init(ffmpegPath: String = "/usr/local/bin/ffmpeg", ffprobePath: String = "/usr/local/bin/ffprobe") {
        self.ffmpegURL = URL(fileURLWithPath: ffmpegPath)
        self.ffprobeURL = URL(fileURLWithPath: ffprobePath)
        self.vspipeURL = Self.findInPath("vspipe")
    }

    /// Whether VapourSynth/QTGMC is available
    var isVapourSynthAvailable: Bool { vspipeURL != nil }

    /// Search common paths for a binary
    static func findInPath(_ name: String) -> URL? {
        let searchPaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ]
        for path in searchPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    // MARK: - Probe

    func probe(file: URL) async throws -> ProbeResult {
        let args = [
            "-v", "quiet",
            "-analyzeduration", "100M",
            "-probesize", "100M",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            file.path
        ]

        let output = try await runProcess(executable: ffprobeURL, arguments: args)
        guard let data = output.data(using: .utf8) else {
            throw FFmpegError.invalidOutput
        }
        return try JSONDecoder().decode(ProbeResult.self, from: data)
    }

    /// Read embedded chapters from a video file (e.g. the MP4s HandBrake produces).
    /// Returns an empty array when the file has no chapter track.
    func probeChapters(file: URL) async throws -> [ChapterInfo] {
        let args = [
            "-v", "quiet",
            "-print_format", "json",
            "-show_chapters",
            file.path
        ]

        let output = try await runProcess(executable: ffprobeURL, arguments: args)
        guard let data = output.data(using: .utf8) else {
            throw FFmpegError.invalidOutput
        }

        struct ChaptersResult: Codable {
            let chapters: [RawChapter]?

            struct RawChapter: Codable {
                let startTime: String?
                let endTime: String?
                let tags: [String: String]?

                enum CodingKeys: String, CodingKey {
                    case startTime = "start_time"
                    case endTime = "end_time"
                    case tags
                }
            }
        }

        let result = try JSONDecoder().decode(ChaptersResult.self, from: data)
        return (result.chapters ?? []).map {
            ChapterInfo(
                start: Double($0.startTime ?? "0") ?? 0,
                end: Double($0.endTime ?? "0") ?? 0,
                title: $0.tags?["title"]
            )
        }
    }

    // MARK: - Black Frame Detection

    func detectBlackFrames(
        input: ConcatInput,
        threshold: Double = 0.95,
        minDuration: Double = 0.8,
        onProgress: @Sendable @escaping (Double) -> Void = { _ in }
    ) async throws -> SceneBreakDetection {
        var args = input.ffmpegInputArgs
        args += [
            "-vf", "blackdetect=d=\(minDuration):pix_th=\(threshold)",
            "-af", "silencedetect=n=-40dB:d=\(minDuration)",
            "-f", "null",
            "-"
        ]

        try Task.checkCancellation()

        let process = Process()
        // Below the UI. These run while somebody is using the window, and
        // an encode or a batch of frame decodes that outranks the main
        // thread is an app that stops responding — which for this library
        // means not being able to close it when someone walks in.
        process.qualityOfService = .utility
        process.executableURL = ffmpegURL
        process.arguments = args

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        var totalDuration: Double?
        var stderrBuffer = ""

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            stderrBuffer += chunk

            if totalDuration == nil {
                totalDuration = Self.parseDuration(from: stderrBuffer)
            }
            if let dur = totalDuration, let current = Self.parseTime(from: chunk) {
                let prog = min(current / dur, 1.0)
                onProgress(prog)
            }
        }

        try process.run()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                process.terminationHandler = { _ in
                    continuation.resume()
                }
            }
        } onCancel: {
            process.terminate()
        }

        stderrPipe.fileHandleForReading.readabilityHandler = nil

        if Task.isCancelled { throw FFmpegError.cancelled }

        return SceneBreakDetection(
            blackFrames: parseBlackDetect(stderrBuffer),
            silentSections: parseSilenceDetect(stderrBuffer)
        )
    }

    // MARK: - Extract Chapter

    func extractChapter(from input: URL, to output: URL, startTime: Double? = nil, duration: Double? = nil) async throws {
        var args = ["-i", input.path]

        if let ss = startTime {
            args += ["-ss", String(format: "%.3f", ss)]
        }
        if let t = duration {
            args += ["-t", String(format: "%.3f", t)]
        }

        args += ["-c", "copy", "-y", output.path]

        _ = try await runProcess(executable: ffmpegURL, arguments: args, captureStderr: true, allowNonZero: false)
    }

    // MARK: - Encode

    func encode(
        input: ConcatInput,
        output: URL,
        crf: Int,
        preset: String,
        audioBitrate: Int,
        deinterlace: Bool,
        deinterlaceFilter: String,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        var args = input.ffmpegInputArgs

        // Video filters
        if deinterlace {
            args += ["-vf", deinterlaceFilter]
        }

        args += [
            "-c:v", "libx265",
            "-crf", "\(crf)",
            "-preset", preset,
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", "\(audioBitrate)k",
            "-movflags", "+faststart",
            "-y",
            output.path
        ]

        try await runProcessWithProgress(
            executable: ffmpegURL,
            arguments: args,
            onProgress: onProgress
        )
    }

    // MARK: - Field Order Detection

    func detectFieldOrder(input: ConcatInput) async throws -> String {
        var args = [String]()
        if !input.isSingleFile {
            args += ["-f", "concat", "-safe", "0"]
        }
        args += [
            "-v", "quiet",
            "-select_streams", "v:0",
            "-show_entries", "stream=field_order",
            "-of", "default=noprint_wrappers=1:nokey=1",
            input.inputURL.path
        ]

        let output = try await runProcess(executable: ffprobeURL, arguments: args)
        let fieldOrder = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if fieldOrder.contains("bb") || fieldOrder.contains("bottom") {
            return "bff"
        } else if fieldOrder.contains("tt") || fieldOrder.contains("top") {
            return "tff"
        }
        // Default to TFF (most common for NTSC DVDs)
        return "tff"
    }

    // MARK: - VapourSynth/QTGMC Encode

    /// Generate a VapourSynth script for QTGMC deinterlacing.
    /// QTGMC doubles frame rate: 480i @ 29.97fps → 480p @ 59.94fps
    func generateVapourSynthScript(inputPath: URL, fieldOrder: String, qtgmcPreset: String) -> String {
        let tffValue = fieldOrder.lowercased() == "tff" ? "True" : "False"

        return """
        import vapoursynth as vs
        import havsfunc as haf

        core = vs.core
        clip = core.ffms2.Source(source='\(inputPath.path)')

        # QTGMC deinterlacing: 480i @ 29.97fps → 480p @ 59.94fps
        clip = haf.QTGMC(clip, Preset='\(qtgmcPreset)', TFF=\(tffValue))

        clip.set_output()
        """
    }

    /// Encode using VapourSynth QTGMC pipeline: vspipe --y4m | ffmpeg
    /// This produces 59.94fps progressive output from interlaced DVD content.
    func encodeWithQTGMC(
        input: URL,
        output: URL,
        crf: Int,
        preset: String,
        audioBitrate: Int,
        qtgmcPreset: String,
        fieldOrder: String,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        guard let vspipe = vspipeURL else {
            throw FFmpegError.binaryNotFound("vspipe")
        }

        try Task.checkCancellation()

        // 1. Extract audio to temp WAV file (with progress)
        let audioFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioFile) }

        let audioArgs = [
            "-i", input.path,
            "-map", "0:a",
            "-acodec", "pcm_s16le",
            "-y",
            audioFile.path
        ]
        try await runProcessWithProgress(executable: ffmpegURL, arguments: audioArgs) { _ in
            // Audio extraction is fast — just keep alive
            onProgress(0.01)
        }

        // 2. Generate VapourSynth script
        let scriptContent = generateVapourSynthScript(
            inputPath: input,
            fieldOrder: fieldOrder,
            qtgmcPreset: qtgmcPreset
        )
        let scriptFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("deinterlace_\(UUID().uuidString).vpy")
        defer { try? FileManager.default.removeItem(at: scriptFile) }
        try scriptContent.write(to: scriptFile, atomically: true, encoding: .utf8)

        // 3. Run vspipe | ffmpeg pipeline
        let vspipeProcess = Process()
        vspipeProcess.qualityOfService = .utility
        vspipeProcess.executableURL = vspipe
        vspipeProcess.arguments = ["-c", "y4m", "-p", scriptFile.path, "-"]

        let ffmpegProcess = Process()
        ffmpegProcess.qualityOfService = .utility
        ffmpegProcess.executableURL = ffmpegURL
        ffmpegProcess.arguments = [
            "-i", "pipe:",
            "-i", audioFile.path,
            "-map", "0:v",
            "-map", "1:a",
            "-c:v", "libx265",
            "-preset", preset,
            "-crf", "\(crf)",
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", "\(audioBitrate)k",
            "-movflags", "+faststart",
            "-y",
            output.path
        ]

        // Pipe vspipe stdout → ffmpeg stdin
        let pipe = Pipe()
        vspipeProcess.standardOutput = pipe
        vspipeProcess.standardError = FileHandle.nullDevice
        ffmpegProcess.standardInput = pipe

        let stderrPipe = Pipe()
        ffmpegProcess.standardOutput = FileHandle.nullDevice
        ffmpegProcess.standardError = stderrPipe

        var totalDuration: Double?
        var stderrBuffer = ""

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            stderrBuffer += chunk

            if totalDuration == nil {
                totalDuration = Self.parseDuration(from: stderrBuffer)
            }
            if let dur = totalDuration, let current = Self.parseTime(from: chunk) {
                let prog = min(current / dur, 1.0)
                onProgress(prog)
            }
        }

        try vspipeProcess.run()
        try ffmpegProcess.run()

        // Close vspipe stdout in parent so ffmpeg gets EOF when vspipe exits
        // (vspipe writes to the pipe, ffmpeg reads from it)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                ffmpegProcess.terminationHandler = { _ in
                    continuation.resume()
                }
            }
        } onCancel: {
            vspipeProcess.terminate()
            ffmpegProcess.terminate()
        }

        stderrPipe.fileHandleForReading.readabilityHandler = nil

        // Wait for vspipe to finish
        vspipeProcess.waitUntilExit()

        if ffmpegProcess.terminationStatus != 0 {
            if Task.isCancelled { throw FFmpegError.cancelled }
            throw FFmpegError.processFailed(ffmpegProcess.terminationStatus, stderrBuffer)
        }

        if vspipeProcess.terminationStatus != 0 {
            throw FFmpegError.processFailed(vspipeProcess.terminationStatus, "VapourSynth/QTGMC processing failed")
        }
    }

    // MARK: - Encode with time bounds (no temp file needed)

    func encodeWithBounds(
        input: ConcatInput,
        output: URL,
        crf: Int,
        preset: String,
        audioBitrate: Int,
        deinterlace: Bool,
        deinterlaceFilter: String,
        startTime: Double?,
        duration: Double?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        var args = input.ffmpegInputArgs

        if let ss = startTime {
            args += ["-ss", String(format: "%.3f", ss)]
        }
        if let t = duration {
            args += ["-t", String(format: "%.3f", t)]
        }

        if deinterlace {
            args += ["-vf", deinterlaceFilter]
        }

        args += [
            "-c:v", "libx265",
            "-crf", "\(crf)",
            "-preset", preset,
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", "\(audioBitrate)k",
            "-movflags", "+faststart",
            "-y",
            output.path
        ]

        try await runProcessWithProgress(
            executable: ffmpegURL,
            arguments: args,
            onProgress: onProgress
        )
    }

    // MARK: - Extract Subtitles

    func extractSubtitles(from input: URL, streamIndex: Int, to output: URL) async throws {
        let args = [
            "-i", input.path,
            "-map", "0:\(streamIndex)",
            "-c:s", "srt",
            "-y",
            output.path
        ]

        _ = try await runProcess(executable: ffmpegURL, arguments: args, captureStderr: true, allowNonZero: false)
    }

    // MARK: - Concatenate

    func concatenate(
        files: [URL],
        to output: URL,
        onProgress: @Sendable @escaping (Double) -> Void = { _ in }
    ) async throws {
        let listContent = files.map { "file '\($0.path)'" }.joined(separator: "\n")
        let listFile = FileManager.default.temporaryDirectory.appendingPathComponent("concat_\(UUID().uuidString).txt")
        try listContent.write(to: listFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: listFile) }

        let args = [
            "-f", "concat",
            "-safe", "0",
            "-i", listFile.path,
            "-c", "copy",
            "-y",
            output.path
        ]

        try await runProcessWithProgress(
            executable: ffmpegURL,
            arguments: args,
            onProgress: onProgress
        )
    }

    // MARK: - Public Process Runner

    /// Run ffmpeg with arbitrary arguments. Returns stderr output.
    func runFFmpeg(arguments: [String]) async throws -> String {
        try await runProcess(executable: ffmpegURL, arguments: arguments, captureStderr: true, allowNonZero: false)
    }

    /// Run ffmpeg with progress reporting.
    func runFFmpegWithProgress(
        arguments: [String],
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        try await runProcessWithProgress(executable: ffmpegURL, arguments: arguments, onProgress: onProgress)
    }

    /// Run ffmpeg and track progress by output file size growth.
    /// Use this for `-c copy` operations where ffmpeg doesn't report time= progress.
    func runFFmpegTrackingFileSize(
        arguments: [String],
        outputFile: URL,
        expectedBytes: Int64,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        try Task.checkCancellation()

        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = ffmpegURL
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        try process.run()

        // Poll file size in background
        let pollTask = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let size = (try? FileManager.default.attributesOfItem(atPath: outputFile.path)[.size] as? Int64) ?? 0
                let progress = expectedBytes > 0 ? min(Double(size) / Double(expectedBytes), 0.99) : 0
                onProgress(progress)
            }
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                process.terminationHandler = { _ in
                    continuation.resume()
                }
            }
        } onCancel: {
            process.terminate()
        }

        pollTask.cancel()
        onProgress(1.0)

        if process.terminationStatus != 0 {
            if Task.isCancelled { throw FFmpegError.cancelled }
            throw FFmpegError.processFailed(process.terminationStatus, "stream copy failed")
        }
    }

    /// Run `cropdetect` over a slice of a file and hand back ffmpeg's stderr,
    /// where the filter prints its verdicts. See `CropDetector` for why the
    /// slice starts a way in rather than at 0.
    ///
    /// `-f null -` decodes without writing anything: the point is the filter's
    /// commentary, not an output file.
    func runCropDetect(_ file: URL, seek: Double, duration: Double) async throws -> String {
        try await runProcess(
            executable: ffmpegURL,
            arguments: ["-hide_banner", "-nostdin",
                        "-ss", String(format: "%.0f", seek),
                        "-t", String(format: "%.0f", duration),
                        "-i", file.path,
                        // 24 = how black counts as black. The default (24) is
                        // right for DVD, whose "black" bars carry noise.
                        "-vf", "cropdetect=24:2:0",
                        "-f", "null", "-"],
            captureStderr: true,
            // A short clip past the end exits non-zero with nothing to say;
            // that is an empty answer, not a failure worth throwing over.
            allowNonZero: true)
    }

    // MARK: - Process Execution

    private func runProcess(
        executable: URL,
        arguments: [String],
        captureStderr: Bool = false,
        allowNonZero: Bool = false
    ) async throws -> String {
        try Task.checkCancellation()

        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = executable
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        process.waitUntilExit()

        if !allowNonZero && process.terminationStatus != 0 {
            let stderrStr = String(data: stderrData, encoding: .utf8) ?? ""
            throw FFmpegError.processFailed(process.terminationStatus, stderrStr)
        }

        let data = captureStderr ? stderrData : stdoutData
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func runProcessWithProgress(
        executable: URL,
        arguments: [String],
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        try Task.checkCancellation()

        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = executable
        process.arguments = arguments

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        var totalDuration: Double?
        var stderrBuffer = ""

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            stderrBuffer += chunk

            // Parse duration if not yet known
            if totalDuration == nil {
                totalDuration = Self.parseDuration(from: stderrBuffer)
            }

            // Parse current time for progress
            if let dur = totalDuration, let current = Self.parseTime(from: chunk) {
                let prog = min(current / dur, 1.0)
                onProgress(prog)
            }
        }

        try process.run()

        // Wait for process in a cancellation-aware way
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { _ in
                    continuation.resume()
                }
            }
        } onCancel: {
            process.terminate()
        }

        stderrPipe.fileHandleForReading.readabilityHandler = nil

        if process.terminationStatus != 0 {
            if Task.isCancelled { throw FFmpegError.cancelled }
            throw FFmpegError.processFailed(process.terminationStatus, stderrBuffer)
        }
    }

    // MARK: - Parsing

    private func parseBlackDetect(_ output: String) -> [BlackFrame] {
        // Pattern: black_start:0.0 black_end:1.5 black_duration:1.5
        let pattern = #"black_start:(\d+\.?\d*)\s+black_end:(\d+\.?\d*)\s+black_duration:(\d+\.?\d*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        let range = NSRange(output.startIndex..., in: output)
        return regex.matches(in: output, range: range).compactMap { match in
            guard match.numberOfRanges == 4,
                  let startRange = Range(match.range(at: 1), in: output),
                  let endRange = Range(match.range(at: 2), in: output),
                  let durRange = Range(match.range(at: 3), in: output),
                  let start = Double(output[startRange]),
                  let end = Double(output[endRange]),
                  let dur = Double(output[durRange]) else { return nil }
            return BlackFrame(start: start, end: end, duration: dur)
        }
    }

    private func parseSilenceDetect(_ output: String) -> [SilentSection] {
        // Pattern: silence_start: 120.5 | silence_end: 122.1 | silence_duration: 1.6
        // silencedetect outputs start and end on separate lines, so we match pairs
        let startPattern = #"silence_start:\s*(\d+\.?\d*)"#
        let endPattern = #"silence_end:\s*(\d+\.?\d*)\s*\|\s*silence_duration:\s*(\d+\.?\d*)"#

        guard let startRegex = try? NSRegularExpression(pattern: startPattern),
              let endRegex = try? NSRegularExpression(pattern: endPattern) else { return [] }

        let range = NSRange(output.startIndex..., in: output)

        let starts = startRegex.matches(in: output, range: range).compactMap { match -> Double? in
            guard let r = Range(match.range(at: 1), in: output) else { return nil }
            return Double(output[r])
        }

        let ends = endRegex.matches(in: output, range: range).compactMap { match -> (end: Double, dur: Double)? in
            guard let endR = Range(match.range(at: 1), in: output),
                  let durR = Range(match.range(at: 2), in: output),
                  let end = Double(output[endR]),
                  let dur = Double(output[durR]) else { return nil }
            return (end, dur)
        }

        // Pair them up
        var sections: [SilentSection] = []
        for (idx, start) in starts.enumerated() {
            if idx < ends.count {
                sections.append(SilentSection(start: start, end: ends[idx].end, duration: ends[idx].dur))
            }
        }
        return sections
    }

    private static func parseDuration(from output: String) -> Double? {
        let pattern = #"Duration:\s*(\d+):(\d+):(\d+\.?\d*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let hRange = Range(match.range(at: 1), in: output),
              let mRange = Range(match.range(at: 2), in: output),
              let sRange = Range(match.range(at: 3), in: output),
              let h = Double(output[hRange]),
              let m = Double(output[mRange]),
              let s = Double(output[sRange]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    private static func parseTime(from output: String) -> Double? {
        let pattern = #"time=(\d+):(\d+):(\d+\.?\d*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }

        let matches = regex.matches(in: output, range: NSRange(output.startIndex..., in: output))
        guard let match = matches.last,
              let hRange = Range(match.range(at: 1), in: output),
              let mRange = Range(match.range(at: 2), in: output),
              let sRange = Range(match.range(at: 3), in: output),
              let h = Double(output[hRange]),
              let m = Double(output[mRange]),
              let s = Double(output[sRange]) else { return nil }
        return h * 3600 + m * 60 + s
    }
}
