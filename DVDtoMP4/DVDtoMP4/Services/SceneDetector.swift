import Foundation

struct SceneInfo {
    let sceneNumber: Int
    let startTime: Double
    let endTime: Double  // .infinity means end of file

    var duration: Double {
        endTime.isInfinite ? 0 : endTime - startTime
    }
}

struct SceneMap {
    let titleNumber: Int
    let scenes: [SceneInfo]
}

actor SceneDetector {
    private let ffmpeg: FFmpegService

    init(ffmpeg: FFmpegService) {
        self.ffmpeg = ffmpeg
    }

    /// Detect scenes in a video file using FFmpeg's blackdetect filter.
    /// Reports progress via callback (0.0 - 1.0).
    func detectScenes(
        input: ConcatInput,
        titleNumber: Int,
        onProgress: @Sendable @escaping (Double) -> Void = { _ in }
    ) async throws -> SceneMap {
        let detection = try await ffmpeg.detectBlackFrames(
            input: input,
            onProgress: onProgress
        )

        if detection.blackFrames.isEmpty {
            // No black frames found — treat entire file as one scene
            let probe = try await ffmpeg.probe(file: input.inputURL)
            let duration = probe.format.durationSeconds

            return SceneMap(
                titleNumber: titleNumber,
                scenes: [SceneInfo(sceneNumber: 1, startTime: 0, endTime: duration)]
            )
        }

        let scenes = groupScenes(from: detection)
        return SceneMap(titleNumber: titleNumber, scenes: scenes)
    }

    /// Group scenes using both black frame AND silence detection.
    /// A real scene break = black video + silent audio overlapping in time.
    private func groupScenes(from detection: SceneBreakDetection) -> [SceneInfo] {
        // Find black frames that overlap with silence (the real scene breaks)
        let confirmedBreaks = detection.blackFrames.filter { black in
            // Black frame must be >= 1 second
            guard black.duration >= 1.0 else { return false }

            // Check if any silent section overlaps with this black frame
            return detection.silentSections.contains { silence in
                // Overlap: silence starts before black ends AND silence ends after black starts
                silence.start <= black.end && silence.end >= black.start
            }
        }

        // If no confirmed breaks (no silence data, or no overlap), fall back to black-only
        let breaks = confirmedBreaks.isEmpty ? detection.blackFrames.filter { $0.duration >= 1.0 } : confirmedBreaks

        var scenes: [SceneInfo] = []
        var sceneStart: Double = 0

        for brk in breaks {
            let sceneLength = brk.start - sceneStart

            // Don't create tiny scenes — require at least 60 seconds between splits
            guard sceneLength >= 60.0 else { continue }

            scenes.append(SceneInfo(
                sceneNumber: scenes.count + 1,
                startTime: sceneStart,
                endTime: brk.start
            ))

            sceneStart = brk.end
        }

        // Final scene from last split point to end
        scenes.append(SceneInfo(
            sceneNumber: scenes.count + 1,
            startTime: sceneStart,
            endTime: .infinity
        ))

        return scenes
    }
}
