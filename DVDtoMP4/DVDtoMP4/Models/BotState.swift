import SwiftUI

enum BotState: Equatable {
    case idle
    case mounting
    case extracting
    case detecting
    case encoding
    case organizing
    case done
    case error

    // MARK: - Idle (sleeping)

    static let idleFrames = [
        """
           ┌───┐
           │-_-│
           └─┬─┘
            /|\\
            / \\    z
        """,
        """
           ┌───┐
           │-_-│
           └─┬─┘
            /|\\
            / \\   zz
        """,
        """
           ┌───┐
           │-_-│
           └─┬─┘
            /|\\
            / \\  zzz
        """,
    ]

    // MARK: - Mounting (inserting disc)

    static let mountingFrames = [
        """
           ┌───┐
           │•_•│   ◎
           └─┬─┘
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•_•│  ◎
           └─┬─┘
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•_•│ ◎
           └─┬─┘
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•‿•│◎
           └─┬─┘
            /|\\
            / \\
        """,
    ]

    // MARK: - Extracting (pulling film from disc)

    static let extractingFrames = [
        """
           ┌───┐
           │•_•│
           └─┬─┘ ◎≋
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•_•│
           └─┬─┘ ◎≋≋
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•_•│
           └─┬─┘ ◎≋≋≋
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•‿•│
           └─┬─┘ ◎≋≋≋≋
            /|\\
            / \\
        """,
    ]

    // MARK: - Detecting (scanning with magnifying glass)

    static let detectingFrames = [
        """
           ┌───┐
           │◉_•│ ○
           └─┬─┘/
            /|\\
            / \\
        """,
        """
           ┌───┐
           │•_◉│   ○
           └─┬─┘  /
            /|\\
            / \\
        """,
        """
           ┌───┐
           │◉_•│ ○
           └─┬─┘/
            /|\\
            / \\
        """,
        """
           ┌───┐
         ○ │•_◉│
          \\└─┬─┘
            /|\\
            / \\
        """,
    ]

    // MARK: - Encoding (progress bar animation)

    static let encodingFrames = [
        """
           ┌───┐
           │•_•│
           └─┬─┘
            /|\\ [█░░░]
            / \\
        """,
        """
           ┌───┐
           │•_•│
           └─┬─┘
            /|\\ [██░░]
            / \\
        """,
        """
           ┌───┐
           │•_•│
           └─┬─┘
            /|\\ [███░]
            / \\
        """,
        """
           ┌───┐
           │•‿•│
           └─┬─┘
            /|\\ [████]
            / \\
        """,
    ]

    // MARK: - Organizing (moving files)

    static let organizingFrames = [
        """
           ┌───┐ ☐
           │•_•│/
           └─┬─┘
            /|\\
           ▷/ \\
        """,
        """
           ┌───┐ ☐
           │•_•│/
           └─┬─┘
            /|\\
            / \\▷
        """,
        """
           ┌───┐ ☐
           │•‿•│/
           └─┬─┘
            /|\\
           ▷/ \\
        """,
        """
             ☐
           ┌───┐/
           │•_•│
           └─┬─┘
            /|\\
            / \\▷
        """,
    ]

    // MARK: - Done (celebrating)

    static let doneFrames = [
        """
           ┌───┐
           │^_^│
           └─┬─┘
           \\|/  ✓
            |
           / \\
        """,
        """
           ┌───┐
           │^‿^│
          \\└─┬─┘/
            /|\\
            / \\  ✓
        """,
    ]

    // MARK: - Error

    static let errorFrames = [
        """
           ┌───┐
           │>_<│
           └─┬─┘
            /|\\  !
            / \\
        """,
        """
           ┌───┐
           │x_x│
           └─┬─┘
            /|\\  !
            / \\
        """,
    ]

    // MARK: - Accessors

    var frames: [String] {
        switch self {
        case .idle:       Self.idleFrames
        case .mounting:   Self.mountingFrames
        case .extracting: Self.extractingFrames
        case .detecting:  Self.detectingFrames
        case .encoding:   Self.encodingFrames
        case .organizing: Self.organizingFrames
        case .done:       Self.doneFrames
        case .error:      Self.errorFrames
        }
    }

    var animationSpeed: TimeInterval {
        switch self {
        case .idle:       1.0
        case .mounting:   0.45
        case .extracting: 0.4
        case .detecting:  0.5
        case .encoding:   0.35
        case .organizing: 0.35
        case .done:       0.8
        case .error:      0.8
        }
    }

    var color: Color {
        switch self {
        case .idle:       .secondary
        case .done:       .green
        case .error:      .red
        case .encoding:   .orange
        default:          .accentColor
        }
    }

    var displayName: String {
        switch self {
        case .idle:       "Idle"
        case .mounting:   "Mounting ISO"
        case .extracting: "Extracting Chapters"
        case .detecting:  "Detecting Scenes"
        case .encoding:   "Encoding H.265"
        case .organizing: "Organizing Output"
        case .done:       "Complete!"
        case .error:      "Error"
        }
    }
}
