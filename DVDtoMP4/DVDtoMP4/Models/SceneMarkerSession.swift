import Foundation
import Observation

// SceneMarkerSession: Holds all state for a manual scene marking session.
//
// Why manual markers instead of automatic detection:
// The automatic blackdetect+silencedetect approach (SceneDetector.swift) doesn't work
// reliably for this content type — scene transitions don't consistently use fade-to-black.
// Instead, the user manually scrubs through the video and places markers at scene
// boundaries, then the app splits at those exact points.
//
// Flow:
// 1. User drops a video file → SceneMarkerSession is created
// 2. User optionally provides a source URL → metadata is scraped from it
// 3. User places markers on the timeline (intro, scene 1-N, outro)
// 4. User hits Split → ffmpeg copies each segment to a named file
//
// Markers represent the START of each segment. The segment runs from marker[N].timestamp
// to marker[N+1].timestamp (or end of file for the last marker).

@Observable
final class SceneMarkerSession {
    let videoURL: URL
    var metadata: MovieMetadata?
    var markers: [SceneMarker] = []
    var duration: Double = 0
    var currentTime: Double = 0
    var isLoadingMetadata = false
    var metadataError: String?
    var isSplitting = false
    var splitProgress: Double = 0
    var splitMessage: String?

    // Video info populated from ffprobe — used in output filenames
    var framerate: String = "30fps"
    var resolution: String = "480p"

    init(videoURL: URL) {
        self.videoURL = videoURL
    }

    /// Markers sorted by timestamp — this order determines segment boundaries
    var sortedMarkers: [SceneMarker] {
        markers.sorted { $0.timestamp < $1.timestamp }
    }

    /// Segments derived from sorted markers. Each segment runs from one marker
    /// to the next (or to the end of the video for the last marker).
    var segments: [(marker: SceneMarker, start: Double, end: Double)] {
        let sorted = sortedMarkers
        guard !sorted.isEmpty else { return [] }

        var result: [(marker: SceneMarker, start: Double, end: Double)] = []
        for (i, marker) in sorted.enumerated() {
            let end = (i + 1 < sorted.count) ? sorted[i + 1].timestamp : duration
            result.append((marker: marker, start: marker.timestamp, end: end))
        }
        return result
    }

    /// Export ranges: segments merged where a marker is flagged `joinedWithPrevious`.
    /// A joined marker folds its segment into the preceding range, so e.g. chapters
    /// 1–3 export as one clip. The first range's marker names the output file.
    /// Nothing joined → one range per segment (the original behaviour).
    var exportRanges: [(marker: SceneMarker, start: Double, end: Double)] {
        let segs = segments
        guard !segs.isEmpty else { return [] }
        var ranges: [(marker: SceneMarker, start: Double, end: Double)] = []
        for seg in segs {
            if seg.marker.joinedWithPrevious, var last = ranges.last {
                last.end = seg.end
                ranges[ranges.count - 1] = last
            } else {
                ranges.append(seg)
            }
        }
        return ranges
    }

    /// Add a scene marker at the given time, auto-numbered based on existing scene count
    func addMarker(at time: Double) {
        let sceneCount = markers.filter { $0.type == .scene }.count
        let sceneNumber = sceneCount + 1
        let marker = SceneMarker(
            timestamp: time,
            type: .scene,
            label: "Scene \(sceneNumber)"
        )

        // If we have IAFD metadata, assign the performer for this scene number
        if let meta = metadata,
           let scene = meta.scenes.first(where: { $0.number == sceneNumber }) {
            marker.performer = scene.femalePerformer
        }

        markers.append(marker)
    }

    /// Seed markers from a video's embedded chapters (e.g. MP4s ripped by HandBrake)
    /// so chapter browsing and range export reuse the existing marker machinery:
    /// each chapter becomes a segment boundary; deleting a chapter's marker merges
    /// it into the previous segment. To export "chapters 1–3" as one file, delete
    /// the markers at chapters 2 and 3 so the first segment spans 1 → 4.
    func seedFromChapters(_ chapters: [ChapterInfo]) {
        guard markers.isEmpty else { return }
        for (i, chapter) in chapters.enumerated() {
            let label = chapter.title?.isEmpty == false ? chapter.title! : "Chapter \(i + 1)"
            markers.append(SceneMarker(timestamp: chapter.start, type: .scene, label: label))
        }
    }

    func removeMarker(_ marker: SceneMarker) {
        // A join pairs a marker with the specific marker before it — if that one is
        // deleted, drop the follower's join instead of silently re-targeting it to
        // whatever range now precedes it.
        let sorted = sortedMarkers
        if let idx = sorted.firstIndex(where: { $0.id == marker.id }), idx + 1 < sorted.count {
            sorted[idx + 1].joinedWithPrevious = false
        }
        markers.removeAll { $0.id == marker.id }
        renumberScenes()
    }

    /// Apply IAFD metadata — updates existing scene markers with performer names
    func applyMetadata(_ metadata: MovieMetadata) {
        self.metadata = metadata
        let sceneMarkers = sortedMarkers.filter { $0.type == .scene }
        for (i, marker) in sceneMarkers.enumerated() {
            let sceneNumber = i + 1
            if let scene = metadata.scenes.first(where: { $0.number == sceneNumber }) {
                marker.performer = scene.femalePerformer
            }
        }
    }

    /// Renumber scene markers sequentially after add/remove.
    /// Chapter-seeded markers keep their chapter names — only auto-numbered
    /// "Scene N" labels are rewritten.
    private func renumberScenes() {
        let sceneMarkers = sortedMarkers.filter { $0.type == .scene }
        for (i, marker) in sceneMarkers.enumerated() {
            let sceneNumber = i + 1
            if marker.label.hasPrefix("Scene ") {
                marker.label = "Scene \(sceneNumber)"
            }
            if let meta = metadata,
               let scene = meta.scenes.first(where: { $0.number == sceneNumber }) {
                marker.performer = scene.femalePerformer
            }
        }
    }

    /// Generate the output filename for a segment.
    /// Format: {title} ({year}) - {performer} - Scene N, {fps}, {resolution}.{ext}
    func filename(for marker: SceneMarker, extension ext: String) -> String {
        let title = metadata?.title ?? videoURL.deletingPathExtension().lastPathComponent
        let year = metadata.map { "(\($0.year))" } ?? ""

        var parts = [title]
        if !year.isEmpty { parts.append(year) }

        switch marker.type {
        case .intro:
            parts.append("Intro")
        case .outro:
            parts.append("Outro")
        case .scene:
            if let performer = marker.performer, !performer.isEmpty {
                parts.append(performer)
            }
            parts.append(marker.label)
        }

        // No fps in the name. ffprobe reports an interlaced DVD as 29.97
        // because that is its FRAME rate — the content is 60 fields/sec and
        // bobs to 59.94 — so genuine 60fps material was being stamped
        // "30fps" in its own filename. Cadence is measured properly by the
        // idet probe and lives in metadata.md and the library pill, where a
        // wrong answer can be corrected. A filename can't be.
        parts.append(resolution)

        // Sanitize characters that are invalid in filenames
        let name = parts.joined(separator: " - ")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")

        return "\(name).\(ext)"
    }
}
