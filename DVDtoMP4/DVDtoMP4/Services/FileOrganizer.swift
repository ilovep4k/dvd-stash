import Foundation

actor FileOrganizer {
    private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Organize encoded files into the final output directory.
    func organize(
        encodedFiles: [URL],
        extraction: ExtractionResult,
        baseName: String,
        subtitleFiles: [URL]
    ) async throws -> URL {
        let fm = FileManager.default
        let outputDir = settings.outputDirectory.appendingPathComponent(baseName)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Copy encoded MP4s
        for file in encodedFiles {
            let dest = outputDir.appendingPathComponent(file.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: file, to: dest)
        }

        // Copy menu video
        if settings.keepMenuVideo, let menuVOB = extraction.menuVOB {
            let coverDir = outputDir.appendingPathComponent("cover")
            try fm.createDirectory(at: coverDir, withIntermediateDirectories: true)
            let dest = coverDir.appendingPathComponent("menu.vob")
            if !fm.fileExists(atPath: dest.path) {
                try fm.copyItem(at: menuVOB, to: dest)
            }
        }

        // Copy disc images
        if settings.keepDiscImages, !extraction.imageFiles.isEmpty {
            let imagesDir = outputDir.appendingPathComponent("images")
            try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
            for image in extraction.imageFiles {
                let dest = imagesDir.appendingPathComponent(image.lastPathComponent)
                if !fm.fileExists(atPath: dest.path) {
                    try fm.copyItem(at: image, to: dest)
                }
            }
        }

        // Copy subtitle files
        if !subtitleFiles.isEmpty {
            let subsDir = outputDir.appendingPathComponent("subtitles")
            try fm.createDirectory(at: subsDir, withIntermediateDirectories: true)
            for sub in subtitleFiles {
                let dest = subsDir.appendingPathComponent(sub.lastPathComponent)
                if !fm.fileExists(atPath: dest.path) {
                    try fm.copyItem(at: sub, to: dest)
                }
            }
        }

        // Write metadata
        let metadata: [String: Any] = [
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "titles": extraction.titles.count,
            "scenes": encodedFiles.count,
            "settings": [
                "crf": settings.crfQuality,
                "preset": settings.encodingPreset,
                "audioBitrate": settings.audioBitrate,
                "deinterlace": settings.deinterlaceEnabled,
                "deinterlaceFilter": settings.deinterlaceFilter
            ]
        ]

        let metadataPath = outputDir.appendingPathComponent("conversion_info.json")
        let jsonData = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try jsonData.write(to: metadataPath)

        return outputDir
    }

    /// Clean up temporary workspace.
    func cleanup(workDirectory: URL) {
        try? FileManager.default.removeItem(at: workDirectory)
    }
}
