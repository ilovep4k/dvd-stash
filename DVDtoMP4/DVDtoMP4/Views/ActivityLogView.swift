import SwiftUI

struct ActivityLogView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    /// Hide the routine lines. Not a search box: the question somebody opens
    /// this window to answer is "what went wrong", and that is one click.
    @State private var problemsOnly = false

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var visible: [LogEntry] {
        problemsOnly ? viewModel.logEntries.filter { $0.level != .info } : viewModel.logEntries
    }

    /// The bot, then the log. Line by line, and nothing else.
    ///
    /// This window used to be job cards with the log folded away behind a
    /// chevron — which made it a worse copy of the toast that already pops up
    /// when work starts, and left the actual line-by-line story of what the
    /// machine is doing as the hidden part. Steps live in the toast; what is
    /// about to happen lives in the queue window (⌘E); this is the transcript.
    ///
    /// It is a text view rather than a List for one reason: a List can only
    /// ever hand you one row at a time, and "copy these fifteen lines" is the
    /// whole point of having a log window open.
    var body: some View {
        VStack(spacing: 0) {
            ConversionBotView(
                state: viewModel.currentBotState,
                statusText: viewModel.activeJob?.currentStage.displayName
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            Divider()

            activities
        }
        .frame(minWidth: 340, minHeight: 400)
    }

    private var activities: some View {
        VStack(spacing: 0) {
            // Header
            let shown = visible
            HStack(spacing: 10) {
                Text("Activity")
                    .font(.headline)
                Text("\(shown.count) line\(shown.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle(isOn: $problemsOnly) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                }
                .toggleStyle(.button)
                .help("Only warnings and errors")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        shown.map { "\(Self.stamp.string(from: $0.timestamp))  \($0.message)" }
                            .joined(separator: "\n"),
                        forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Copy every line shown — or just select the ones you want")
                Button {
                    viewModel.clearLog()
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Clear the log")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.controlBackgroundColor))

            Divider()

            LogTextView(entries: shown)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.textBackgroundColor))
    }
}

// DEAD: the log is an NSTextView now (LogTextView); no row renderer left.
struct LogEntryRow: View {
    let entry: LogEntry

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.tertiary)

            Image(systemName: entry.level.icon)
                .font(.caption2)
                .foregroundColor(entry.level.color)
                .frame(width: 12)

            Text(entry.message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(entry.level == .error ? .red : .primary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 1)
    }
}
