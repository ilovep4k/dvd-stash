import Foundation
import Observation

enum JobStatus: String {
    case queued, running, completed, failed, cancelled
}

enum JobType: String {
    case organize, chapterRip, mp4Encode, masterRip

    var label: String {
        switch self {
        case .organize: "Organize DVD"
        case .chapterRip: "Rip Scenes"
        case .mp4Encode: "Encode MP4"
        case .masterRip: "Rip Masters"
        }
    }
}

@Observable
final class ConversionJob: Identifiable {
    let id = UUID()
    let sourceURL: URL
    let createdAt = Date()
    var finishedAt: Date?

    let jobType: JobType
    var status: JobStatus = .queued
    var currentStage: ConversionStage = .queued
    var progress: Double = 0.0
    var currentMessage: String?
    var errorMessage: String?
    var logEntries: [LogEntry] = []

    /// The stages of this job, each with its own row and its own progress.
    ///
    /// A chapter rip is one disc read followed by N cuts, and it used to show
    /// as a single bar: the makemkvcon pass took 0→0.8 and all the cuts shared
    /// 0.8→1.0, so "4 scenes" was one number that spent ten minutes near 20%
    /// and then jumped. Steps say which part is slow (the disc, always) and
    /// which scene is being written.
    ///
    /// This is deliberately NOT sub-jobs. The disc must be read exactly once,
    /// and separate jobs sharing a master is a rule that has to be enforced
    /// somewhere; one job with steps has nowhere to get that wrong.
    var steps: [JobStep] = []

    @Observable
    final class JobStep: Identifiable {
        let id = UUID()
        let label: String
        var status: JobStatus = .queued
        var progress: Double = 0.0
        var detail: String?

        init(label: String) { self.label = label }
    }

    /// Mark a step running/finished and keep the job's own bar in step with
    /// the whole set — one finished step of five is 20%, whatever it was.
    func advance(step index: Int, progress fraction: Double, detail: String? = nil) {
        guard steps.indices.contains(index) else { return }
        let step = steps[index]
        if step.status != .running { step.status = .running }
        step.progress = fraction
        if let detail { step.detail = detail }
        for earlier in steps.prefix(index) where earlier.status != .completed {
            earlier.status = .completed
            earlier.progress = 1
        }
    }

    func finish(step index: Int, detail: String? = nil) {
        guard steps.indices.contains(index) else { return }
        steps[index].status = .completed
        steps[index].progress = 1
        if let detail { steps[index].detail = detail }
    }

    /// Whatever hadn't finished when the job stopped is not left looking busy.
    func failRemainingSteps() {
        for step in steps where step.status == .running || step.status == .queued {
            step.status = .failed
        }
    }

    // Workspace paths (populated during pipeline)
    var mountPoint: URL?
    var workDirectory: URL?

    // Output MP4s produced by the HandBrake rip — surfaced in the UI so the user
    // can open a ripped title in the Scene Marker Editor.
    var rippedOutputs: [URL] = []

    /// Chapter-group rip: one lossless MakeMKV pass over the title, then each
    /// group is cut from that MKV with ffmpeg -c copy. One job = one disc read
    /// = N outputs, each named "{baseName}, {fps}fps, {res}p.mkv" (fps/res are
    /// probed from the ripped file).
    struct ChapterRipSpec {
        let titleIndex: Int          // HandBrake title index (for logging)
        let titleDuration: Double    // seconds — matches the makemkvcon title
        let titleChapterCount: Int   //           (ids differ between scanners)
        /// Every scanned chapter's duration, in order. makemkvcon can drop
        /// cells the scan lists (leading intros especially), which shifts MKV
        /// chapter numbers away from the picker's — these durations are how
        /// the two lists get lined up again before cutting.
        var chapterDurations: [Double] = []
        let groups: [Group]          // ordered scene groups
        let outputDirectory: URL     // <project>/Scenes
        let jobLabel: String         // "{title} — N scene(s)"
        /// Full-title scrub flow: when the rip finishes, open the (single)
        /// output MKV in the Scene Marker Editor for frame-accurate boundary
        /// review before splitting.
        var openInEditor: Bool = false

        struct Group {
            let chapters: ClosedRange<Int>  // 1-based chapter numbers
            let baseName: String            // "{title} ({year}) - {performer} - Scene N"
        }
    }
    var chapterSpec: ChapterRipSpec?

    /// One lossless master → one MP4, encoded on this Mac. The last leg of the
    /// pipeline: rips stop at MKV, this turns them into the shelf copy.
    struct MP4EncodeSpec {
        let input: URL           // <project>/Source/MKV/<scene>.mkv
        let output: URL          // <project>/Scenes/<scene>.mp4
        let projectFolder: URL   // for the project event log
        let label: String        // scene base name, for the job row
    }
    var mp4Spec: MP4EncodeSpec?

    /// Read a disc ONCE, into a lossless Master per Title worth keeping.
    /// Everything after this — scene boundaries, previews, re-cuts — happens
    /// against those local files (ADR 0002), so the disc is never read again.
    struct MasterRipSpec {
        struct Title {
            let index: Int          // HandBrake title index
            let duration: Double    // seconds — matches the makemkvcon title
            let chapterCount: Int   //           (ids differ between scanners)
        }
        let titles: [Title]         // everything not marked Junk
        let projectFolder: URL
        let label: String
    }
    var masterSpec: MasterRipSpec?

    var displayName: String {
        if let spec = chapterSpec { return spec.jobLabel }
        if let spec = mp4Spec { return "\(spec.label) → MP4" }
        if let spec = masterSpec { return spec.label }
        let name = sourceURL.deletingPathExtension().lastPathComponent
        // A VIDEO_TS folder is anonymous — the DVD's name is its parent folder.
        if name.uppercased() == "VIDEO_TS" {
            return sourceURL.deletingLastPathComponent().lastPathComponent
        }
        return name
    }

    var isISO: Bool {
        sourceURL.pathExtension.lowercased() == "iso"
    }

    var progressPercentage: String {
        "\(Int(progress * 100))%"
    }

    init(sourceURL: URL, jobType: JobType = .chapterRip) {
        self.sourceURL = sourceURL
        self.jobType = jobType
    }

    func log(_ message: String, level: LogEntry.Level = .info) {
        logEntries.append(LogEntry(message: message, level: level))
    }
}
