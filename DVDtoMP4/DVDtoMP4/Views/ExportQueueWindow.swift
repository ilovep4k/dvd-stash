import SwiftUI

/// The Export Queue, in a window of its own (⌘E).
///
/// A filmstrip where the Activity window has its bot. The two windows get
/// opened for different reasons and end up side by side on the same screen, so
/// each needs to be identifiable from across a desk — and the bot belongs to
/// the one that ANIMATES while work happens. Nothing here animates; this is a
/// list of what has not started yet.
struct ExportQueueWindow: View {
    @Environment(ConversionViewModel.self) private var viewModel

    /// Everything counted as "waiting": gathered titles, queued jobs, and
    /// masters owed an MP4. Three different kinds of not-yet, one number.
    private var waiting: Int {
        viewModel.exportQueue.count
            + viewModel.jobs.filter { $0.status == .queued }.count
            + viewModel.mp4Backlog.count
    }

    /// Work that has stopped, newest last. Failures included — a failed rip
    /// used to be visible in the Activity window's job list, and when that
    /// list was replaced by the log there was nowhere left to see one. A job
    /// that failed silently is the same as a job that never ran.
    private var finished: [ConversionJob] {
        viewModel.jobs.filter { $0.status == .completed || $0.status == .failed
                                || $0.status == .cancelled }
    }

    var body: some View {
        VStack(spacing: 0) {
            filmstrip
            Divider()
            QueuePanel()
            if !finished.isEmpty {
                Divider()
                finishedSection
            }
        }
        .frame(minWidth: 320, minHeight: 380)
    }

    private var finishedSection: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Finished")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    viewModel.clearCompleted()
                } label: {
                    Image(systemName: "trash").font(.caption)
                }
                .buttonStyle(.plain)
                .help("Clear the finished jobs from this list")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(finished) { job in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: job.status == .completed
                                  ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(job.status == .completed ? .green : .red)
                                .font(.caption)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(job.displayName)
                                    .font(.caption)
                                    .lineLimit(1)
                                // The whole reason this section exists.
                                if let error = job.errorMessage, !error.isEmpty {
                                    Text(error)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(3)
                                        .textSelection(.enabled)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .frame(maxHeight: 180)
        }
    }

    /// Sprocket holes and a count. Deliberately static — see the type comment.
    private var filmstrip: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary)
                    .frame(width: 54, height: 38)
                HStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(spacing: 3) {
                            ForEach(0..<4, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(.background)
                                    .frame(width: 4, height: 4)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .frame(width: 54, height: 38)
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Export Queue")
                    .font(.headline)
                Text(waiting == 0 ? "Nothing waiting"
                                  : "\(waiting) waiting to be made")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
