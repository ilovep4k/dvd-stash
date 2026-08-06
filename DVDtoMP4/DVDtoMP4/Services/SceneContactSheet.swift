import Foundation
import AppKit

// A contact sheet for a scene that hasn't been ripped yet.
//
// catalog.sh makes contact sheets from finished video files. This one is
// needed EARLIER — while the scene is still a set of chapter boundaries — so
// you can tell what a scene actually contains before spending a disc read and
// an encode on it. There is no file to sample, so the frames come off the disc
// the same way the Scene Ripper's chips do: exact cell byte offsets from the
// IFO, one decode per sample.
//
// It samples across the scene's whole span rather than its chapters, so a
// scene made of one long chapter is covered as well as one made of eight.
enum SceneContactSheet {
    /// Frames per sheet. Twelve is the most that stays readable at the size
    /// anyone actually looks at it, and it is 12 decodes (~1 s each on the
    /// NAS) — a sheet you wait a moment for, not a minute.
    static let samples = 12
    static let columns = 4
    /// 480 px cells, matching tools/ContactSheet.swift and docker/contactsheet.sh
    /// — a sheet is the same artefact whichever machine made it.
    static let tileWidth = 480

    /// Where this scene's sheet lives. Named after the scene so it is
    /// recognisable in Screens/ next to whatever catalog.sh has left there.
    static func url(project: DVDProject, title: Int, group: ChapterGroup) -> URL {
        let name = "\(project.title) - \(group.label) (title \(title)) contact.jpg"
            .replacingOccurrences(of: "/", with: "-")
        return project.screensFolder.appendingPathComponent(name)
    }

    static func existing(project: DVDProject, title: Int, group: ChapterGroup) -> URL? {
        let candidate = url(project: project, title: title, group: group)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Where in the title each sample falls, as (chapter, seconds past that
    /// chapter's start). Spread evenly across the scene and nudged off the
    /// very start, which is the fade-in.
    static func samplePoints(chapters: [HandBrakeChapter],
                             range: ClosedRange<Int>,
                             count: Int = samples) -> [(chapter: Int, offset: Int)] {
        let inScene = chapters.filter { range.contains($0.index) }
        let total = inScene.reduce(0.0) { $0 + $1.duration }
        guard total > 0, count > 0 else { return [] }
        var points: [(Int, Int)] = []
        for i in 0..<count {
            // Sample at the MIDDLE of each of `count` equal slices — the first
            // sample lands inside the opening slice rather than on the black
            // frame at 0, and the last lands before the closing fade.
            var target = total * (Double(i) + 0.5) / Double(count)
            for chapter in inScene {
                if target < chapter.duration {
                    points.append((chapter.index, max(0, Int(target))))
                    break
                }
                target -= chapter.duration
            }
        }
        return points
    }

    /// Decode the samples and compose them into one JPEG. Returns where it
    /// landed, or throws whatever the decoder complained about.
    static func build(project: DVDProject, source: URL, title: HandBrakeTitle,
                     group: ChapterGroup,
                     onProgress: @MainActor @escaping (Double) -> Void) async throws -> URL {
        let points = samplePoints(chapters: title.chapters, range: group.range)
        guard !points.isEmpty else { throw ChapterThumbError.ifoParse("scene has no duration") }
        let service = ChapterThumbnailService()
        var images: [NSImage] = []
        var stamps: [String] = []
        for (i, point) in points.enumerated() {
            let duration = title.chapters.first { $0.index == point.chapter }?.duration ?? 0
            // One bad sample must not cost the whole sheet — a cell that won't
            // decode is simply missing from the grid.
            if let thumb = try? await service.scrubFrame(source: source, titleIndex: title.index,
                                                         chapter: point.chapter,
                                                         offsetSeconds: point.offset,
                                                         chapterDuration: duration),
               let image = NSImage(contentsOf: thumb.url) {
                images.append(image)
                stamps.append(hhmmss(titleTime(of: point, in: title.chapters)))
            }
            let done = Double(i + 1) / Double(points.count)
            await MainActor.run { onProgress(done) }
        }
        guard !images.isEmpty else { throw ChapterThumbError.ifoParse("no frames could be decoded") }

        let destination = url(project: project, title: title.index, group: group)
        try FileManager.default.createDirectory(at: project.screensFolder,
                                                withIntermediateDirectories: true)
        let span = group.range.lowerBound == group.range.upperBound
            ? "chapter \(group.range.lowerBound)"
            : "chapters \(group.range.lowerBound)–\(group.range.upperBound)"
        let who = group.performer.isEmpty ? "" : " — \(group.performer)"
        try compose(images, to: destination,
                    heading: "\(project.title) — \(group.label)\(who)",
                    subtitle: "Title \(title.index)  •  \(span)  •  \(hhmmss(group.duration))",
                    stamps: stamps)
        AppleDouble.strip(destination)
        return destination
    }

    /// Where a sample falls in the TITLE, not in its chapter — a stamp of
    /// "0:00:12" on every cell would say nothing about where you are.
    static func titleTime(of point: (chapter: Int, offset: Int),
                          in chapters: [HandBrakeChapter]) -> Double {
        let before = chapters.filter { $0.index < point.chapter }
            .reduce(0.0) { $0 + $1.duration }
        return before + Double(point.offset)
    }

    /// Grid them into one image, in the house style.
    ///
    /// That style is not a preference — it is `tools/ContactSheet.swift` and
    /// `docker/contactsheet.sh`, which already agree with each other so a sheet
    /// made on the Mac and one made on the NAS are the same artefact. This one
    /// used to be a bare grid of tiles: no header, no gutters, no timestamps,
    /// which made it obviously a different tool's output sitting in the same
    /// Screens/ folder. Matched now: dark ground, header band with the title
    /// and the facts, 6 px gutters, bold timestamp bottom-right of every cell
    /// on a shadow plate.
    static func compose(_ images: [NSImage], to destination: URL,
                        heading: String = "", subtitle: String = "",
                        stamps: [String] = []) throws {
        let aspect = images[0].size.height > 0 ? images[0].size.width / images[0].size.height : 4.0 / 3.0
        let cellW = CGFloat(tileWidth)
        let cellH = (cellW / aspect).rounded()
        let pad: CGFloat = 6
        let headerH: CGFloat = heading.isEmpty ? 0 : (subtitle.isEmpty ? 62 : 88)
        let rows = Int(ceil(Double(images.count) / Double(columns)))
        let sheetW = CGFloat(columns) * cellW + CGFloat(columns + 1) * pad
        let sheetH = headerH + CGFloat(rows) * cellH + CGFloat(rows + 1) * pad

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(sheetW), pixelsHigh: Int(sheetH),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw ChapterThumbError.ifoParse("could not allocate the contact sheet canvas") }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

        NSColor(white: 0.08, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: sheetW, height: sheetH).fill()

        func draw(_ text: String, at point: NSPoint, size: CGFloat,
                  color: NSColor, bold: Bool = false) {
            (text as NSString).draw(at: point, withAttributes: [
                .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                .foregroundColor: color,
            ])
        }

        // AppKit is y-up; the header sits at the TOP of the sheet.
        if !heading.isEmpty {
            draw(heading, at: NSPoint(x: 16, y: sheetH - 38), size: 26, color: .white, bold: true)
            if !subtitle.isEmpty {
                draw(subtitle, at: NSPoint(x: 16, y: sheetH - 66), size: 16,
                     color: NSColor(white: 0.7, alpha: 1))
            }
        }
        let headerY = sheetH - headerH

        for (i, image) in images.enumerated() {
            let column = i % columns
            let row = i / columns
            let x = pad + CGFloat(column) * (cellW + pad)
            let yTop = headerY - pad - CGFloat(row) * (cellH + pad)
            let cell = NSRect(x: x, y: yTop - cellH, width: cellW, height: cellH)
            image.draw(in: cell, from: .zero, operation: .copy, fraction: 1.0)

            guard i < stamps.count, !stamps[i].isEmpty else { continue }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 20),
                .foregroundColor: NSColor.white,
            ]
            let stamp = stamps[i] as NSString
            let size = stamp.size(withAttributes: attrs)
            let origin = NSPoint(x: cell.maxX - size.width - 8, y: cell.minY + 6)
            NSColor(white: 0, alpha: 0.55).setFill()
            NSRect(x: origin.x - 4, y: origin.y - 2,
                   width: size.width + 8, height: size.height + 4).fill()
            stamp.draw(at: origin, withAttributes: attrs)
        }

        // AppKit's compressionFactor is QUALITY, not compression: 1.0 is
        // lossless-ish and 0.0 is a mess. 0.85 was leaving visible blocking on
        // 480 px cells of noisy DVD source, where JPEG has the least to work
        // with. 0.95 costs a few hundred KB a sheet and stops it.
        guard let jpeg = rep.representation(
            using: NSBitmapImageRep.FileType.jpeg,
            properties: [NSBitmapImageRep.PropertyKey.compressionFactor: 0.95])
        else { throw ChapterThumbError.ifoParse("could not encode the contact sheet") }
        try jpeg.write(to: destination, options: Data.WritingOptions.atomic)
    }

    /// "1:23:45" — the same stamp format both reference tools print.
    static func hhmmss(_ seconds: Double) -> String {
        let t = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }
}

#if DEBUG
extension SceneContactSheet {
    static let selfTest: Void = {
        func chapters(_ durations: [Double]) -> [HandBrakeChapter] {
            durations.enumerated().map {
                HandBrakeChapter(index: $0.offset + 1, startTime: 0, duration: $0.element, name: nil)
            }
        }
        // A scene of several chapters is sampled across ALL of them, not just
        // the first — the failure that would make every sheet look the same.
        let many = samplePoints(chapters: chapters([600, 600, 600]), range: 1...3, count: 6)
        assert(many.count == 6)
        assert(Set(many.map(\.chapter)) == Set([1, 2, 3]), "every chapter contributes")

        // A single long chapter still gets 12 distinct points spread through it.
        let one = samplePoints(chapters: chapters([1800]), range: 1...1)
        assert(one.count == samples)
        assert(Set(one.map(\.offset)).count == samples, "no duplicate frames")
        assert(one.first!.offset > 0, "never the fade-in at 0")
        assert(one.last!.offset < 1800, "never past the end")

        // A scene with no duration asks for nothing rather than dividing by 0.
        assert(samplePoints(chapters: chapters([0]), range: 1...1).isEmpty)

        // Stamps are positions in the TITLE. A sample 30 s into chapter 3 of
        // three 600 s chapters is at 20:30, not 0:30 — the whole point of
        // printing them.
        let three = chapters([600, 600, 600])
        assert(titleTime(of: (chapter: 3, offset: 30), in: three) == 1230)
        assert(titleTime(of: (chapter: 1, offset: 30), in: three) == 30)
        assert(hhmmss(1230) == "0:20:30")
        assert(hhmmss(3661) == "1:01:01")
    }()
}
#endif
