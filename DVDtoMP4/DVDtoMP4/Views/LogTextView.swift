import SwiftUI
import AppKit

/// The log as real text, not a list of rows.
///
/// A `List` gives one selection per row: you can copy a line, and only a line.
/// The thing anyone actually wants out of a log — drag across fifteen lines and
/// paste them somewhere — needs a text view, so this is one. ⌘A, ⌘C and the
/// find bar come with it rather than being rebuilt.
///
/// Timestamps are part of the line on purpose. The complaint this exists to
/// answer was "it hung for 20 minutes and the log doesn't show why", and the
/// first thing that tells you is a gap between two timestamps.
struct LogTextView: NSViewRepresentable {
    let entries: [LogEntry]
    /// Stick to the newest line, the way a terminal does — unless the reader
    /// has scrolled up, which is them saying they are reading something else.
    var follow = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        /// How many entries are already in the text view, so an append costs
        /// one line rather than re-laying out the whole buffer on every log
        /// call. The log is written to during rips — this runs a lot.
        var rendered = 0
        /// The buffer is trimmed from the FRONT at 1000 entries. When that
        /// happens the counter above is meaningless, and this is how we know.
        var firstID: UUID?
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = false
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        // Wrap rather than scroll sideways: these lines are sentences, and a
        // horizontal scrollbar on a log is a line you never finish reading.
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage else { return }
        let coordinator = context.coordinator

        if entries.isEmpty {
            storage.setAttributedString(NSAttributedString(string: ""))
            coordinator.rendered = 0
            coordinator.firstID = nil
            return
        }
        // A trim from the front invalidates the count, so start over.
        let rebuild = coordinator.firstID != entries.first?.id || coordinator.rendered > entries.count
        let new = rebuild ? entries : Array(entries.dropFirst(coordinator.rendered))
        guard rebuild || !new.isEmpty else { return }

        let appended = NSMutableAttributedString()
        for entry in new { appended.append(line(for: entry)) }
        if rebuild {
            storage.setAttributedString(appended)
        } else {
            storage.append(appended)
        }
        coordinator.rendered = entries.count
        coordinator.firstID = entries.first?.id

        guard follow, atBottom(scrollView) || rebuild else { return }
        textView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
    }

    /// Within a line of the end. Anywhere else means the reader scrolled up
    /// to look at something, and yanking them back down loses their place.
    private func atBottom(_ scrollView: NSScrollView) -> Bool {
        let clip = scrollView.contentView
        let height = scrollView.documentView?.bounds.height ?? 0
        return clip.bounds.maxY >= height - 24
    }

    private func line(for entry: LogEntry) -> NSAttributedString {
        let stamp = Self.formatter.string(from: entry.timestamp)
        let text = "\(stamp)  \(entry.message)\n"
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: Self.colour(entry.level),
        ])
    }

    private static func colour(_ level: LogEntry.Level) -> NSColor {
        switch level {
        case .info: .labelColor
        case .warning: .systemOrange
        case .error: .systemRed
        }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
