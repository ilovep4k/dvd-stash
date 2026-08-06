import SwiftUI

struct LogEntry: Identifiable {
    let id = UUID()
    let timestamp = Date()
    let message: String
    let level: Level

    enum Level {
        case info, warning, error

        var color: Color {
            switch self {
            case .info:    .primary
            case .warning: .orange
            case .error:   .red
            }
        }

        var icon: String {
            switch self {
            case .info:    "info.circle"
            case .warning: "exclamationmark.triangle"
            case .error:   "xmark.circle"
            }
        }
    }
}
