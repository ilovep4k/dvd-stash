import SwiftUI

struct StatusBarView: View {
    @Environment(ConversionViewModel.self) private var viewModel

    var body: some View {
        HStack(spacing: 12) {
            Text("DVD Stash v1.0.0")
                .font(.caption)
                .foregroundStyle(.tertiary)

            if viewModel.hasCheckedDependencies {
                Divider()
                    .frame(height: 12)

                depBadge("FFmpeg", ready: viewModel.ffmpegReady)
                depBadge("QTGMC", ready: viewModel.qtgmcReady)
            }

            Spacer()

            if let job = viewModel.activeJob {
                Text("\(job.currentStage.displayName) — \(job.currentMessage ?? "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 4) {
                Circle()
                    .fill(viewModel.isProcessing ? Color.green : Color.gray)
                    .frame(width: 6, height: 6)

                Text(viewModel.isProcessing ? "Processing" : "Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
    }

    private func depBadge(_ name: String, ready: Bool) -> some View {
        HStack(spacing: 3) {
            Circle()
                .fill(ready ? Color.green : Color.orange)
                .frame(width: 6, height: 6)
            Text(name)
                .font(.caption2)
                .foregroundStyle(ready ? Color.secondary : Color.orange)
        }
        .help(ready ? "\(name) is installed and ready" : "\(name) is not available — check Activity Log for details")
    }
}
