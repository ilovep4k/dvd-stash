import Foundation

actor Encoder {
    private let ffmpeg: FFmpegService
    private let settings: AppSettings

    init(ffmpeg: FFmpegService, settings: AppSettings) {
        self.ffmpeg = ffmpeg
        self.settings = settings
    }

    /// Encode a single scene to H.265 MP4.
    /// Uses QTGMC (VapourSynth) for 59.94fps output when available, falls back to bwdif/yadif.
    func encodeScene(
        input: ConcatInput,
        output: URL,
        scene: SceneInfo,
        fieldOrder: String?,
        onStatus: @Sendable @escaping (String) -> Void,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        let vsAvailable = await ffmpeg.isVapourSynthAvailable
        let useQTGMC = settings.useQTGMC && settings.deinterlaceEnabled && vsAvailable

        if useQTGMC {
            // --- QTGMC Pipeline ---

            // Step 1: Extract scene segment to temp file (QTGMC/ffms2 needs a single file)
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("qtgmc_scene_\(UUID().uuidString).mpg")
            defer { try? FileManager.default.removeItem(at: tempFile) }

            onStatus("Extracting segment to temp file...")
            var extractArgs = input.ffmpegInputArgs
            if scene.startTime > 0 {
                extractArgs += ["-ss", String(format: "%.3f", scene.startTime)]
            }
            if !scene.endTime.isInfinite {
                extractArgs += ["-t", String(format: "%.3f", scene.endTime - scene.startTime)]
            }
            extractArgs += ["-c", "copy", "-y", tempFile.path]

            // Estimate expected file size from source VOBs
            let expectedBytes: Int64
            if input.isSingleFile {
                expectedBytes = (try? FileManager.default.attributesOfItem(atPath: input.inputURL.path)[.size] as? Int64) ?? 0
            } else {
                // Read concat list to sum up VOB sizes
                let listContent = (try? String(contentsOf: input.inputURL)) ?? ""
                expectedBytes = listContent.components(separatedBy: .newlines).reduce(Int64(0)) { total, line in
                    guard line.hasPrefix("file '"), let path = line.split(separator: "'").dropFirst().first else { return total }
                    let size = (try? FileManager.default.attributesOfItem(atPath: String(path))[.size] as? Int64) ?? 0
                    return total + size
                }
            }

            try await ffmpeg.runFFmpegTrackingFileSize(
                arguments: extractArgs,
                outputFile: tempFile,
                expectedBytes: expectedBytes
            ) { progress in
                onProgress(progress * 0.05)  // 0-5%
            }
            onStatus("Segment extracted")

            // Step 2: Detect field order
            let detectedFieldOrder: String
            if let fo = fieldOrder {
                detectedFieldOrder = fo
            } else {
                onStatus("Detecting field order (TFF/BFF)...")
                detectedFieldOrder = try await ffmpeg.detectFieldOrder(
                    input: ConcatInput(inputURL: tempFile, concatListFile: nil, isSingleFile: true)
                )
                onStatus("Field order: \(detectedFieldOrder.uppercased())")
            }

            // Step 3: Extract audio to WAV + generate VapourSynth script + run vspipe|ffmpeg
            onStatus("Starting QTGMC encode (audio extraction → deinterlace → H.265)...")
            try await ffmpeg.encodeWithQTGMC(
                input: tempFile,
                output: output,
                crf: settings.crfQuality,
                preset: settings.encodingPreset,
                audioBitrate: settings.audioBitrate,
                qtgmcPreset: settings.qtgmcPreset,
                fieldOrder: detectedFieldOrder,
                onProgress: { progress in
                    onProgress(0.05 + progress * 0.95)  // 5-100%
                }
            )
            onStatus("QTGMC encode complete")

        } else {
            // --- FFmpeg-only path ---
            onStatus("Encoding with FFmpeg (\(settings.deinterlaceEnabled ? settings.deinterlaceFilter : "no deinterlace"))...")
            try await ffmpeg.encodeWithBounds(
                input: input,
                output: output,
                crf: settings.crfQuality,
                preset: settings.encodingPreset,
                audioBitrate: settings.audioBitrate,
                deinterlace: settings.deinterlaceEnabled,
                deinterlaceFilter: settings.deinterlaceFilter,
                startTime: scene.startTime > 0 ? scene.startTime : nil,
                duration: scene.endTime.isInfinite ? nil : scene.endTime - scene.startTime,
                onProgress: onProgress
            )
            onStatus("Encode complete")
        }
    }

    /// Encode all scenes for a title.
    func encodeTitle(
        input: ConcatInput,
        scenes: SceneMap,
        outputDirectory: URL,
        baseName: String,
        onStatus: @Sendable @escaping (String) -> Void,
        onSceneProgress: @Sendable @escaping (Int, Int, Double) -> Void
    ) async throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        // Detect field order once per title (for QTGMC)
        let fieldOrder: String?
        let vsAvail = await ffmpeg.isVapourSynthAvailable
        if settings.useQTGMC && settings.deinterlaceEnabled && vsAvail {
            onStatus("Detecting field order for title \(scenes.titleNumber)...")
            fieldOrder = try await ffmpeg.detectFieldOrder(input: input)
            onStatus("Field order: \(fieldOrder?.uppercased() ?? "unknown")")
        } else {
            fieldOrder = nil
        }

        var outputFiles: [URL] = []
        let totalScenes = scenes.scenes.count

        for (index, scene) in scenes.scenes.enumerated() {
            try Task.checkCancellation()

            let sceneName = String(format: "Title_%02d_Scene_%02d", scenes.titleNumber, scene.sceneNumber)
            let outputPath = outputDirectory.appendingPathComponent("\(baseName)_\(sceneName).mp4")

            onStatus("Starting scene \(index + 1)/\(totalScenes): \(sceneName)")

            try await encodeScene(
                input: input,
                output: outputPath,
                scene: scene,
                fieldOrder: fieldOrder,
                onStatus: onStatus
            ) { progress in
                onSceneProgress(index + 1, totalScenes, progress)
            }

            let fileSize = (try? fm.attributesOfItem(atPath: outputPath.path)[.size] as? Int) ?? 0
            let sizeMB = String(format: "%.1f", Double(fileSize) / 1_000_000)
            onStatus("Completed \(sceneName) (\(sizeMB) MB)")

            outputFiles.append(outputPath)
        }

        return outputFiles
    }

    /// Extract subtitles from a title's input.
    func extractSubtitles(
        from input: ConcatInput,
        to directory: URL,
        onStatus: @Sendable @escaping (String) -> Void
    ) async throws -> [URL] {
        guard settings.extractSubtitles else { return [] }

        onStatus("Probing for subtitle tracks...")
        let probe = try await ffmpeg.probe(file: input.inputURL)
        let subtitleStreams = probe.streams?.enumerated().filter { $0.element.codecType == "subtitle" } ?? []

        guard !subtitleStreams.isEmpty else {
            onStatus("No subtitle tracks found")
            return []
        }

        onStatus("Found \(subtitleStreams.count) subtitle track(s), extracting...")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var outputFiles: [URL] = []

        for (idx, stream) in subtitleStreams {
            let outputPath = directory.appendingPathComponent("subtitle_\(idx).srt")
            onStatus("Extracting subtitle track \(idx + 1)/\(subtitleStreams.count)...")
            do {
                try await ffmpeg.extractSubtitles(from: input.inputURL, streamIndex: idx, to: outputPath)
                outputFiles.append(outputPath)
                onStatus("Subtitle track \(idx + 1) extracted")
            } catch {
                onStatus("Subtitle track \(idx + 1) failed (non-fatal)")
                continue
            }
        }

        return outputFiles
    }
}
