import SwiftUI

enum ConversionStage: String, CaseIterable {
    case queued      = "Queued"
    case mounting    = "Mounting"
    case extracting  = "Extracting"
    case detecting   = "Detecting Scenes"
    case encoding    = "Encoding"
    case organizing  = "Organizing"
    case complete    = "Complete"

    var displayName: String { rawValue }

    var color: Color {
        switch self {
        case .queued:     .secondary
        case .mounting:   .blue
        case .extracting: .blue
        case .detecting:  .cyan
        case .encoding:   .orange
        case .organizing: .purple
        case .complete:   .green
        }
    }

    var icon: String {
        switch self {
        case .queued:     "clock"
        case .mounting:   "opticaldisc"
        case .extracting: "film"
        case .detecting:  "waveform.path.ecg"
        case .encoding:   "cpu"
        case .organizing: "folder"
        case .complete:   "checkmark.circle.fill"
        }
    }

    var botState: BotState {
        switch self {
        case .queued:     .idle
        case .mounting:   .mounting
        case .extracting: .extracting
        case .detecting:  .detecting
        case .encoding:   .encoding
        case .organizing: .organizing
        case .complete:   .done
        }
    }
}
