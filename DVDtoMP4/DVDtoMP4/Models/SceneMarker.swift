import Foundation
import Observation

enum MarkerType: String, CaseIterable {
    case intro
    case scene
    case outro

    var displayName: String {
        switch self {
        case .intro: "Intro"
        case .scene: "Scene"
        case .outro: "Outro"
        }
    }
}

@Observable
final class SceneMarker: Identifiable {
    let id = UUID()
    var timestamp: Double // seconds from start
    var type: MarkerType
    var label: String // e.g. "Scene 1", "Intro"
    var performer: String? // female performer name from IAFD
    var joinedWithPrevious: Bool = false // merge this segment into the previous export range

    init(timestamp: Double, type: MarkerType, label: String, performer: String? = nil) {
        self.timestamp = timestamp
        self.type = type
        self.label = label
        self.performer = performer
    }
}
