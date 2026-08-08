import SwiftUI

/// What the machine is doing, on screen only while it is doing it.
///
/// It shows the SAME card the Activity window shows — the job, its four steps,
/// which one is running, which are done, and the error if one failed. That is
/// the thing worth putting in front of somebody: a stream of log lines says
/// text is happening, a card with Tidy ticked and Scan Disc spinning says
/// where the work has got to.
///
/// It sizes to its contents and never scrolls. A toast you have to scroll is a
/// window, and there is already a window (⌘L) for reading back through
/// everything; this one only has to answer "what is happening right now",
/// which is a question with a short answer.
///
/// It appears by itself when work starts and takes itself away ten seconds
/// after the last thing finishes. The delay is the point: a step that ends by
/// printing why it failed would otherwise vanish in the same frame as the
/// message.
struct ActivityToast: View {
    @Environment(ConversionViewModel.self) private var viewModel

    @State private var showing = false
    /// How tall the list is allowed to be. Dragged by the grip on the top
    /// edge; the panel stays pinned bottom-right, so height is the only
    /// dimension a person can want more of.
    @State private var listHeight: CGFloat = 190
    /// Height when the drag began, so a drag is applied to where it started
    /// rather than compounding frame by frame.
    @State private var dragStart: CGFloat?

    private static let minHeight: CGFloat = 90
    private static let maxHeight: CGFloat = 560

    /// Everything the queue knows about, in the queue's own order.
    ///
    /// Running AND queued, because "what is about to happen" is half the
    /// question this panel answers — it used to show only what was running,
    /// capped at three, with the rest behind a sentence pointing at another
    /// window. The cap existed because it could not scroll. It scrolls now.
    private var jobs: [ConversionJob] {
        viewModel.jobs.filter { $0.status == .running || $0.status == .queued }
    }

    /// Work with no job behind it — a lone scan, a metadata fetch, a rename.
    /// Without this the toast would be blank during exactly the operations
    /// that have no queue entry.
    private var fallbackLines: [LogEntry] {
        Array(viewModel.logEntries.suffix(3))
    }

    var body: some View {
        Group {
            if showing {
                card
                    .frame(width: 430)
                    .padding(12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: showing)
        // Restarts whenever the machine goes busy or idle. Busy shows it at
        // once; idle counts down, and going busy again cancels the countdown
        // by restarting the task.
        .task(id: viewModel.isWorking) {
            if viewModel.isWorking { showing = true; return }
            guard showing else { return }
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            showing = false
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            grip
            header
            Divider()
            if jobs.isEmpty {
                // Nothing queued is running, but something is happening.
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(fallbackLines) { entry in
                        HStack(alignment: .top, spacing: 5) {
                            Image(systemName: entry.level.icon)
                                .font(.system(size: 9))
                                .foregroundColor(entry.level.color)
                                .frame(width: 11)
                            Text(entry.message)
                                .font(.system(size: 11))
                                .foregroundStyle(entry.level == .error ? .red : .secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } else {
                // The SAME row the sidebar draws. There was a second renderer
                // here showing the same job differently, which is two answers
                // to one question and no way to keep them agreeing.
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(jobs) { job in
                            JobRowView(job: job)
                                .contextMenu { JobContextMenu(job: job) }
                        }
                    }
                    .padding(.trailing, 2)
                }
                .frame(height: min(listHeight, Self.maxHeight))
            }
        }
        .padding(12)
        .floatingCard()
    }

    /// Drag the top edge to make the list taller.
    ///
    /// Not a window: it stays pinned bottom-right and cannot be moved. Height
    /// is the dimension that actually runs out — seven queued organizes do not
    /// fit in a panel sized for one.
    private var grip: some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(.tertiary)
            .frame(width: 34, height: 4)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle().inset(by: -8))
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let base = dragStart ?? listHeight
                        dragStart = base
                        // Dragging UP grows it, so the delta is inverted.
                        listHeight = min(Self.maxHeight,
                                         max(Self.minHeight, base - value.translation.height))
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .help("Drag to resize")
    }

    private var header: some View {
        HStack(spacing: 7) {
            if viewModel.isWorking {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 12, height: 12)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            // It is called Jobs because that is what the sidebar calls the
            // same list. One name for one thing.
            Text("Jobs")
                .font(.caption.weight(.semibold))
            if jobs.isEmpty {
                Text(viewModel.activityHeadline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                let running = jobs.filter { $0.status == .running }.count
                Text(running > 0 ? "\(running) running, \(jobs.count - running) queued"
                                 : "\(jobs.count) queued")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            // A minus, not a cross: this hides the panel until the next job
            // starts. It has never cancelled anything, and a cross on a panel
            // full of running work reads like it might.
            Button {
                showing = false
            } label: {
                Image(systemName: "minus").font(.caption2)
            }
            .buttonStyle(.plain)
            .help("Hide until the next job starts")
        }
    }
}

extension ConversionViewModel {
    /// Is anything actually happening?
    ///
    /// Deliberately built from the states the UI already keeps rather than a
    /// new flag every caller has to remember to set: a busy flag maintained by
    /// hand is one `defer` away from leaving the toast up forever.
    var isWorking: Bool {
        !organizeStep.isEmpty
            || sceneRenameBusy
            || !contactSheetProgress.isEmpty
            || jobs.contains { $0.status == .running || $0.status == .queued }
    }

    /// One line naming the work, preferring the thing a person pressed. An
    /// organize step is a button they just clicked; a job is something the
    /// queue got round to.
    var activityHeadline: String {
        if let step = organizeStep.values.first {
            let others = organizeStep.count - 1
            return step.title + (others > 0 ? " — and \(others) more project\(others == 1 ? "" : "s")" : "")
        }
        if sceneRenameBusy { return "Matching scenes to the breakdown" }
        if !contactSheetProgress.isEmpty { return "Building contact sheets" }
        if let job = activeJob {
            return "\(job.displayName) — \(job.currentStage.displayName)"
        }
        let waiting = jobs.filter { $0.status == .queued }.count
        if waiting > 0 { return "\(waiting) job\(waiting == 1 ? "" : "s") queued" }
        return "Done"
    }

    /// Work that belongs in the queue view.
    var queuedOrRunningCount: Int {
        jobs.filter { $0.status == .running || $0.status == .queued }.count
    }
}
