import SwiftUI

/// The actions for one job, wherever its row is drawn.
///
/// This used to live on a list in ContentView that nothing renders any more —
/// the queue moved to the sidebar and the Activity window and left its context
/// menu behind, so a running encode had no way to be stopped at all. Attaching
/// it to the ROW means every place a job appears gets the same menu, which is
/// the only version of this that can't drift apart again.
struct JobContextMenu: View {
    let job: ConversionJob
    @Environment(ConversionViewModel.self) private var viewModel

    var body: some View {
        if job.status == .running {
            if viewModel.isJobPaused {
                Button("Resume") { viewModel.resumeCurrentJob() }
            } else if viewModel.canPauseJob {
                Button("Pause") { viewModel.pauseCurrentJob() }
            }
            Button("Cancel", role: .destructive) { viewModel.cancelJob(job) }
            Divider()
        }
        if job.status == .queued {
            Button("Remove from Queue") { viewModel.removeJob(job) }
            Divider()
        }
        if job.status == .completed || job.status == .failed || job.status == .cancelled {
            Button("Re-run") { Task { await viewModel.rerunJob(job) } }
            Button("Remove", role: .destructive) { viewModel.removeJob(job) }
            Divider()
        }
        Button("Reveal Source in Finder") {
            NSWorkspace.shared.selectFile(job.sourceURL.path, inFileViewerRootedAtPath: "")
        }
    }
}

struct JobRowView: View {
    let job: ConversionJob
    @Environment(ConversionViewModel.self) private var viewModel

    /// One stage of a multi-part job. Queued stages are dimmed rather than
    /// hidden — seeing that four cuts are still to come is the point.
    @ViewBuilder
    private func stepRow(_ step: ConversionJob.JobStep) -> some View {
        HStack(spacing: 6) {
            Group {
                switch step.status {
                case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .running: ProgressView().controlSize(.mini)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                case .cancelled: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                case .queued: Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .font(.caption2)
            .frame(width: 12)
            Text(step.label)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(step.status == .queued ? .tertiary : .secondary)
            if let detail = step.detail, step.status != .queued {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            if step.status == .running, step.progress > 0 {
                Text("\(Int(step.progress * 100))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: job.currentStage.icon)
                    .foregroundColor(stageColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.displayName)
                        .font(.headline)
                        .lineLimit(1)

                    Text(statusLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if job.status == .running {
                    Text(job.progressPercentage)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                statusBadge
            }

            if job.status == .running {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .tint(stageColor)
            }

            // One row per stage: the disc pass, then a cut per scene. Which
            // part is slow is the whole question while a rip is running, and
            // a single bar could not answer it.
            if !job.steps.isEmpty, job.status == .running || job.status == .failed {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(job.steps) { step in
                        stepRow(step)
                    }
                }
                .padding(.leading, 24)
                .padding(.top, 2)
            }

            if let message = job.currentMessage, job.status == .running {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            // Ripped titles — click one to open it in the Scene Marker Editor
            // (same path as dropping a video file).
            if job.status == .completed && !job.rippedOutputs.isEmpty {
                DisclosureGroup("Ripped titles (\(job.rippedOutputs.count))") {
                    ForEach(job.rippedOutputs, id: \.self) { url in
                        HStack {
                            Text(url.lastPathComponent)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Open in Editor") {
                                viewModel.openSceneEditor(url: url)
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 4)
        .help("Source: \(job.sourceURL.path)")
    }

    private var statusLabel: String {
        switch job.status {
        case .queued:    "Queued"
        case .running:   job.currentStage.displayName
        case .completed: "Completed"
        case .failed:    job.errorMessage ?? "Failed"
        case .cancelled: "Cancelled"
        }
    }

    private var stageColor: Color {
        switch job.status {
        case .completed: .green
        case .failed:    .red
        case .cancelled: .orange
        case .running:   job.currentStage.color
        default:         .secondary
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch job.status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        case .cancelled:
            Image(systemName: "minus.circle.fill")
                .foregroundColor(.orange)
        case .queued:
            Image(systemName: "clock")
                .foregroundColor(.secondary)
        case .running:
            EmptyView()
        }
    }
}
