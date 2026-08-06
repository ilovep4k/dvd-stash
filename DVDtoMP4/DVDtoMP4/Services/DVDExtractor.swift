import Foundation

struct TitleInfo {
    let titleNumber: Int
    let duration: Double
    let chapters: Int
    let audioStreams: Int
    let discPath: URL    // Root disc path (mount point or folder containing VIDEO_TS)
}

/// Represents input for FFmpeg — either a single file or a concat list of VOBs.
struct ConcatInput {
    let inputURL: URL
    let concatListFile: URL?
    let isSingleFile: Bool

    /// FFmpeg input arguments for this source
    var ffmpegInputArgs: [String] {
        if isSingleFile {
            return ["-i", inputURL.path]
        } else {
            return ["-f", "concat", "-safe", "0", "-i", inputURL.path]
        }
    }

    init(inputURL: URL, concatListFile: URL? = nil, isSingleFile: Bool = true) {
        self.inputURL = inputURL
        self.concatListFile = concatListFile
        self.isSingleFile = isSingleFile
    }
}

struct ExtractionResult {
    let titles: [TitleInfo]
    let discPath: URL
    let longestTitle: Int
    let menuVOB: URL?
    let imageFiles: [URL]
}

// MARK: - lsdvd JSON parsing

private struct LsdvdOutput: Codable {
    let device: String?
    let title: String?
    let track: [LsdvdTrack]?
    let longest_track: Int?

    enum CodingKeys: String, CodingKey {
        case device, title, track, longest_track
    }
}

private struct LsdvdTrack: Codable {
    let ix: Int
    let length: Double
    let chapter: [LsdvdChapter]?
    let audio: [LsdvdAudio]?
}

private struct LsdvdChapter: Codable {
    let ix: Int
    let length: Double
}

private struct LsdvdAudio: Codable {
    let ix: Int
    let langcode: String?
    let language: String?
}

actor DVDExtractor {
    private let ffmpeg: FFmpegService

    init(ffmpeg: FFmpegService) {
        self.ffmpeg = ffmpeg
    }

    /// Extract DVD structure using lsdvd (libdvdread) for proper title/chapter parsing.
    /// Falls back to VOB scanning if lsdvd is not available.
    func extract(discPath: URL, minDuration: Int) async throws -> ExtractionResult {
        // Try lsdvd first (same library as Handbrake)
        if let result = try? await extractWithLsdvd(discPath: discPath, minDuration: minDuration) {
            return result
        }

        // Fallback: scan VOB files directly
        let videoTSPath = discPath.appendingPathComponent("VIDEO_TS")
        return try await extractFromVOBs(videoTSPath: videoTSPath, discPath: discPath, minDuration: minDuration)
    }

    // MARK: - lsdvd-based extraction (preferred)

    private func extractWithLsdvd(discPath: URL, minDuration: Int) async throws -> ExtractionResult {
        guard let lsdvdPath = findBinary("lsdvd") else {
            throw NSError(domain: "DVDExtractor", code: 1, userInfo: [NSLocalizedDescriptionKey: "lsdvd not found"])
        }

        let process = Process()
        // Below the UI. These run while somebody is using the window, and
        // an encode or a batch of frame decodes that outranks the main
        // thread is an app that stops responding — which for this library
        // means not being able to close it when someone walks in.
        process.qualityOfService = .utility
        process.executableURL = URL(fileURLWithPath: lsdvdPath)
        process.arguments = ["-Oj", discPath.path]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errStr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "DVDExtractor", code: 2, userInfo: [NSLocalizedDescriptionKey: "lsdvd failed: \(errStr)"])
        }

        let lsdvd = try JSONDecoder().decode(LsdvdOutput.self, from: stdoutData)

        var titles: [TitleInfo] = []
        for track in lsdvd.track ?? [] {
            guard track.length >= Double(minDuration) else { continue }

            titles.append(TitleInfo(
                titleNumber: track.ix,
                duration: track.length,
                chapters: track.chapter?.count ?? 1,
                audioStreams: track.audio?.count ?? 1,
                discPath: discPath
            ))
        }

        // Find menu VOB and images
        let videoTSPath = discPath.appendingPathComponent("VIDEO_TS")
        let menuVOB = findMenuVOB(in: videoTSPath)
        let imageFiles = findImageFiles(in: discPath)

        return ExtractionResult(
            titles: titles,
            discPath: discPath,
            longestTitle: lsdvd.longest_track ?? titles.first?.titleNumber ?? 1,
            menuVOB: menuVOB,
            imageFiles: imageFiles
        )
    }

    // MARK: - VOB-based fallback

    private func extractFromVOBs(videoTSPath: URL, discPath: URL, minDuration: Int) async throws -> ExtractionResult {
        let fm = FileManager.default
        let contents = try fm.contentsOfDirectory(at: videoTSPath, includingPropertiesForKeys: nil)
        let vobFiles = contents
            .filter { $0.pathExtension.uppercased() == "VOB" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var titleGroups: [Int: [URL]] = [:]
        var menuVOB: URL?

        for vob in vobFiles {
            let name = vob.deletingPathExtension().lastPathComponent.uppercased()
            if name.hasPrefix("VIDEO_TS") || name.hasPrefix("VTS_00") {
                if menuVOB == nil { menuVOB = vob }
                continue
            }
            let parts = name.split(separator: "_")
            guard parts.count >= 3, parts[0] == "VTS",
                  let titleNum = Int(parts[1]), let partNum = Int(parts[2]) else { continue }
            if partNum == 0 { continue }
            titleGroups[titleNum, default: []].append(vob)
        }

        var titles: [TitleInfo] = []
        for titleNum in titleGroups.keys.sorted() {
            guard let vobs = titleGroups[titleNum], !vobs.isEmpty else { continue }
            do {
                let probe = try await ffmpeg.probe(file: vobs[0])
                let duration = probe.format.durationSeconds * Double(vobs.count)
                guard duration >= Double(minDuration) else { continue }
                titles.append(TitleInfo(
                    titleNumber: titleNum,
                    duration: duration,
                    chapters: 1,
                    audioStreams: 1,
                    discPath: discPath
                ))
            } catch { continue }
        }

        return ExtractionResult(
            titles: titles,
            discPath: discPath,
            longestTitle: titles.max(by: { $0.duration < $1.duration })?.titleNumber ?? 1,
            menuVOB: menuVOB,
            imageFiles: findImageFiles(in: discPath)
        )
    }

    // MARK: - Create input for FFmpeg

    /// Create a ConcatInput for a DVD title by finding its VOB files.
    /// lsdvd tells us which title to extract; we find the VOBs and create a concat list.
    /// For DVDs with a single VTS, all titles share the same VOBs — we use -t duration to select.
    func createTitleInput(title: TitleInfo, in workDir: URL) throws -> ConcatInput {
        let videoTSPath = title.discPath.appendingPathComponent("VIDEO_TS")
        let fm = FileManager.default

        // Find VOB files for the title's VTS
        // Most DVDs: all titles in VTS_01. We concat all VTS_01_N.VOB files.
        let contents = (try? fm.contentsOfDirectory(at: videoTSPath, includingPropertiesForKeys: nil)) ?? []
        let allVOBs = contents
            .filter { $0.pathExtension.uppercased() == "VOB" }
            .filter { !$0.lastPathComponent.uppercased().hasPrefix("VIDEO_TS") }
            .filter {
                let name = $0.deletingPathExtension().lastPathComponent.uppercased()
                let parts = name.split(separator: "_")
                // Skip part 0 (menu VOB for each VTS)
                return parts.count >= 3 && parts[0] == "VTS" && Int(parts[2]) != 0
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !allVOBs.isEmpty else {
            throw NSError(domain: "DVDExtractor", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "No VOB files found for title \(title.titleNumber)"])
        }

        if allVOBs.count == 1 {
            return ConcatInput(inputURL: allVOBs[0])
        }

        let listFile = workDir.appendingPathComponent("concat_title_\(title.titleNumber).txt")
        let content = allVOBs.map { "file '\($0.path)'" }.joined(separator: "\n")
        try content.write(to: listFile, atomically: true, encoding: .utf8)
        return ConcatInput(inputURL: listFile, concatListFile: listFile, isSingleFile: false)
    }

    // MARK: - Helpers

    private func findBinary(_ name: String) -> String? {
        let paths = ["/usr/local/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/bin/\(name)"]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func findMenuVOB(in videoTSPath: URL) -> URL? {
        let candidates = ["VIDEO_TS.VOB", "VTS_00_1.VOB"]
        for name in candidates {
            let url = videoTSPath.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func findImageFiles(in directory: URL) -> [URL] {
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "bmp", "tiff", "tif"]
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var images: [URL] = []
        for case let fileURL as URL in enumerator {
            if imageExtensions.contains(fileURL.pathExtension.lowercased()) {
                images.append(fileURL)
            }
        }
        return images
    }
}
