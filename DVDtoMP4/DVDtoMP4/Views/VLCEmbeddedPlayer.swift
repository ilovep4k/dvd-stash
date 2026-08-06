import SwiftUI
import AppKit

// Embedded VLC playback: the panel's video engine is libvlc, dynamically
// loaded from the user's installed VLC.app (LGPL, dynamic linking — nothing
// vendored into the repo). Plays everything VLC plays — MKV, VOB, AVI, and
// DVD ISOs — inline in the preview panel. If VLC.app is missing the view
// falls back to a "install VLC" notice with an Open-with-system button.
//
// ponytail: minimal C-API surface (new/play/pause/seek/length/release) —
// upgrade to the full VLCKit framework only if menus/subtitle UI are needed.

/// dlopen bridge to VLC.app's libvlc. Loaded once; nil when VLC isn't installed.
final class LibVLC: @unchecked Sendable {
    static let shared = LibVLC()

    private typealias NewFn = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?) -> OpaquePointer?
    private typealias MediaNewPathFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>) -> OpaquePointer?
    /// dvd:// locations — libdvdnav drives the menus from these.
    private typealias MediaNewLocationFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>) -> OpaquePointer?
    private typealias SetIntInputFn = @convention(c) (OpaquePointer?, Int32) -> Void
    private typealias NavigateFn = @convention(c) (OpaquePointer?, UInt32) -> Void
    private typealias GetTitleFn = @convention(c) (OpaquePointer?) -> Int32
    private typealias PlayerFromMediaFn = @convention(c) (OpaquePointer?) -> OpaquePointer?
    private typealias SetNSObjectFn = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Void
    private typealias PlayFn = @convention(c) (OpaquePointer?) -> Int32
    private typealias VoidFn = @convention(c) (OpaquePointer?) -> Void
    private typealias IsPlayingFn = @convention(c) (OpaquePointer?) -> Int32
    private typealias GetPositionFn = @convention(c) (OpaquePointer?) -> Float
    private typealias SetPositionFn = @convention(c) (OpaquePointer?, Float) -> Void
    private typealias GetLengthFn = @convention(c) (OpaquePointer?) -> Int64
    private typealias TakeSnapshotFn = @convention(c) (OpaquePointer?, UInt32, UnsafePointer<CChar>, UInt32, UInt32) -> Int32
    private typealias SetMuteFn = @convention(c) (OpaquePointer?, Int32) -> Void
    private typealias SetDeinterlaceFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Void

    private let libvlcNew: NewFn
    private let mediaNewPath: MediaNewPathFn
    private let mediaRelease: VoidFn
    private let playerNewFromMedia: PlayerFromMediaFn
    private let playerSetNSObject: SetNSObjectFn
    private let playerPlay: PlayFn
    private let playerPause: VoidFn
    private let playerStop: VoidFn
    private let playerRelease: VoidFn
    private let playerIsPlaying: IsPlayingFn
    private let playerGetPosition: GetPositionFn
    private let playerSetPosition: SetPositionFn
    private let playerGetLength: GetLengthFn
    private let playerTakeSnapshot: TakeSnapshotFn
    private let audioSetMute: SetMuteFn
    /// Optional — VLC 3 signature (mode string, nil disables). Loaded outside
    /// the guard so a future libvlc without it doesn't kill playback.
    private let videoSetDeinterlace: SetDeinterlaceFn?
    /// DVD menu support, all optional: a dvd:// location so libdvdnav runs
    /// the menus, mouse/key input so clicks reach them, and navigate() for
    /// the on-screen arrows.
    private let mediaNewLocationFn: MediaNewLocationFn?
    private let videoSetMouseInputFn: SetIntInputFn?
    private let videoSetKeyInputFn: SetIntInputFn?
    private let playerNavigateFn: NavigateFn?
    /// Which title dvdnav is currently in. The whole reason to boot a disc at
    /// its menu is to learn which menu entry maps to which title number — and
    /// without this you get the menu and still can't tell.
    private let playerGetTitleFn: GetTitleFn?

    let instance: OpaquePointer

    private init?() {
        let vlcRoot = "/Applications/VLC.app/Contents/MacOS"
        guard FileManager.default.fileExists(atPath: "\(vlcRoot)/lib/libvlc.dylib"),
              let handle = dlopen("\(vlcRoot)/lib/libvlc.dylib", RTLD_NOW)
        else { return nil }

        func sym<T>(_ name: String, _ type: T.Type) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        let mediaNewLocation = sym("libvlc_media_new_location", MediaNewLocationFn.self)
        let videoSetMouseInput = sym("libvlc_video_set_mouse_input", SetIntInputFn.self)
        let videoSetKeyInput = sym("libvlc_video_set_key_input", SetIntInputFn.self)
        let navigate = sym("libvlc_media_player_navigate", NavigateFn.self)

        guard let newFn = sym("libvlc_new", NewFn.self),
              let mediaNew = sym("libvlc_media_new_path", MediaNewPathFn.self),
              let mediaRel = sym("libvlc_media_release", VoidFn.self),
              let playerNew = sym("libvlc_media_player_new_from_media", PlayerFromMediaFn.self),
              let setNS = sym("libvlc_media_player_set_nsobject", SetNSObjectFn.self),
              let play = sym("libvlc_media_player_play", PlayFn.self),
              let pause = sym("libvlc_media_player_pause", VoidFn.self),
              let stop = sym("libvlc_media_player_stop", VoidFn.self),
              let release = sym("libvlc_media_player_release", VoidFn.self),
              let isPlaying = sym("libvlc_media_player_is_playing", IsPlayingFn.self),
              let getPos = sym("libvlc_media_player_get_position", GetPositionFn.self),
              let setPos = sym("libvlc_media_player_set_position", SetPositionFn.self),
              let getLen = sym("libvlc_media_player_get_length", GetLengthFn.self),
              let takeSnap = sym("libvlc_video_take_snapshot", TakeSnapshotFn.self),
              let setMute = sym("libvlc_audio_set_mute", SetMuteFn.self)
        else { return nil }

        // libvlc finds its demux/codec plugins via this env var.
        setenv("VLC_PLUGIN_PATH", "\(vlcRoot)/plugins", 1)
        guard let inst = newFn(0, nil) else { return nil }
        videoSetDeinterlace = sym("libvlc_video_set_deinterlace", SetDeinterlaceFn.self)

        mediaNewLocationFn = mediaNewLocation
        videoSetMouseInputFn = videoSetMouseInput
        videoSetKeyInputFn = videoSetKeyInput
        playerNavigateFn = navigate
        // Optional like the rest of the DVD surface — a libvlc without it
        // loses the readout, not playback.
        playerGetTitleFn = sym("libvlc_media_player_get_title", GetTitleFn.self)

        libvlcNew = newFn
        mediaNewPath = mediaNew
        mediaRelease = mediaRel
        playerNewFromMedia = playerNew
        playerSetNSObject = setNS
        playerPlay = play
        playerPause = pause
        playerStop = stop
        playerRelease = release
        playerIsPlaying = isPlaying
        playerGetPosition = getPos
        playerSetPosition = setPos
        playerGetLength = getLen
        playerTakeSnapshot = takeSnap
        audioSetMute = setMute
        instance = inst
    }

    fileprivate func setDeinterlace(_ player: OpaquePointer, mode: String?) {
        guard let videoSetDeinterlace else { return }
        if let mode {
            mode.withCString { videoSetDeinterlace(player, $0) }
        } else {
            videoSetDeinterlace(player, nil)
        }
    }

    // MARK: - Player handle

    final class Player {
        private let lib: LibVLC
        private let player: OpaquePointer

        init?(lib: LibVLC, url: URL, view: NSView, asDVD: Bool = false,
              discTitle: Int? = nil, discChapter: Int? = nil) {
            self.lib = lib
            // "dvd://<path>" hands the disc to libdvdnav, which draws and
            // runs the menus. A plain path plays the longest title straight
            // through with no menu at all.
            //
            // "#title:chapter" is dvdnav's own way of starting somewhere
            // specific — the same MRL the app used to hand to VLC.app. It is
            // what lets a disc play IN the app at the exact title and chapter
            // the picker is working on, instead of losing the window.
            let media: OpaquePointer?
            if asDVD, let newLocation = lib.mediaNewLocationFn {
                var location = "dvd://" + url.path
                if let discTitle {
                    location += "#\(discTitle)" + (discChapter.map { ":\($0)" } ?? "")
                }
                media = location.withCString { newLocation(lib.instance, $0) }
            } else {
                media = url.path.withCString { lib.mediaNewPath(lib.instance, $0) }
            }
            guard let media, let player = lib.playerNewFromMedia(media) else { return nil }
            lib.mediaRelease(media)
            lib.playerSetNSObject(player, Unmanaged.passUnretained(view).toOpaque())
            // Let clicks and keys reach the menu instead of being swallowed.
            lib.videoSetMouseInputFn?(player, asDVD ? 1 : 0)
            lib.videoSetKeyInputFn?(player, asDVD ? 1 : 0)
            self.player = player
        }

        /// libvlc_navigate_mode_t: 0 activate, 1 up, 2 down, 3 left, 4 right,
        /// 5 popup/menu.
        func navigate(_ mode: UInt32) { lib.playerNavigateFn?(player, mode) }
        var supportsMenus: Bool { lib.playerNavigateFn != nil && lib.mediaNewLocationFn != nil }

        /// The title dvdnav is playing, or nil in a menu / before it settles.
        /// libvlc returns -1 when there is no title.
        var currentTitle: Int? {
            guard let get = lib.playerGetTitleFn else { return nil }
            let title = get(player)
            return title >= 0 ? Int(title) : nil
        }

        func play() { _ = lib.playerPlay(player) }
        func pause() { lib.playerPause(player) }
        var isPlaying: Bool { lib.playerIsPlaying(player) != 0 }
        /// 0.0–1.0 through the media.
        var position: Float {
            get { max(0, lib.playerGetPosition(player)) }
            set { lib.playerSetPosition(player, newValue) }
        }
        /// Total length in seconds (0 until the media is parsed).
        var lengthSeconds: Double { Double(lib.playerGetLength(player)) / 1000.0 }

        /// Save the current frame as a PNG at full native size.
        @discardableResult
        func snapshot(to path: String) -> Bool {
            path.withCString { lib.playerTakeSnapshot(player, 0, $0, 0, 0) == 0 }
        }

        func setMuted(_ muted: Bool) {
            lib.audioSetMute(player, muted ? 1 : 0)
        }

        /// Force a deinterlacer ("yadif2x") or nil to disable.
        func setDeinterlace(_ mode: String?) {
            lib.setDeinterlace(player, mode: mode)
        }

        func shutdown() {
            lib.playerStop(player)
            lib.playerRelease(player)
        }
    }

    func makePlayer(url: URL, view: NSView, asDVD: Bool = false,
                    discTitle: Int? = nil, discChapter: Int? = nil) -> Player? {
        Player(lib: self, url: url, view: view, asDVD: asDVD,
               discTitle: discTitle, discChapter: discChapter)
    }
}

/// Arrow-key seeking that speeds up when you keep pressing.
///
/// One press is a nudge; holding down the same arrow means you are looking for
/// something further away. The third consecutive press in the same direction
/// switches to 30-second strides and stays there until you stop or turn round,
/// so finding a scene boundary is the same gesture whether it is 10 seconds or
/// 10 minutes off.
///
/// A run is broken by DIRECTION as well as by time: reversing is a correction
/// — you have gone too far — and it should land you back in fine steps rather
/// than throwing you 30 seconds the other way.
struct SeekEscalator {
    /// Longer than a comfortable double-tap, shorter than a pause for thought.
    var window: TimeInterval = 0.45
    var fineStep: Double = 5
    var coarseStep: Double = 30
    /// Presses at which the stride grows — the third, as asked.
    var escalateAfter = 3

    private var lastDirection = 0
    private var lastPress = Date.distantPast
    private var run = 0

    /// Seconds to move, signed. `direction` is -1 or 1.
    mutating func step(direction: Int, now: Date) -> Double {
        if direction != lastDirection || now.timeIntervalSince(lastPress) > window {
            run = 1
        } else {
            run += 1
        }
        lastDirection = direction
        lastPress = now
        return Double(direction) * (run >= escalateAfter ? coarseStep : fineStep)
    }
}

#if DEBUG
extension SeekEscalator {
    static func selfTest() {
        var e = SeekEscalator()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        func at(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

        // First two presses nudge; the third and everything after strides.
        assert(e.step(direction: 1, now: at(0)) == 5)
        assert(e.step(direction: 1, now: at(0.2)) == 5)
        assert(e.step(direction: 1, now: at(0.4)) == 30)
        assert(e.step(direction: 1, now: at(0.6)) == 30, "stays coarse while held")

        // A pause resets it — a press a second later is a fresh nudge.
        assert(e.step(direction: 1, now: at(3)) == 5)

        // Reversing is a correction, not a continuation: back to fine steps
        // AND negative, or overshooting would throw you 30 s the other way.
        assert(e.step(direction: 1, now: at(3.2)) == 5)
        assert(e.step(direction: 1, now: at(3.4)) == 30)
        assert(e.step(direction: -1, now: at(3.5)) == -5, "reverse breaks the run")
        assert(e.step(direction: -1, now: at(3.7)) == -5)
        assert(e.step(direction: -1, now: at(3.9)) == -30)
    }
}
#endif

// MARK: - SwiftUI player

/// Inline VLC player: black poster with a play button (NO autoplay), starts
/// muted per the Playback setting, minimal controls (play/pause, scrub, time,
/// mute toggle, frame grab, open in VLC.app).
struct VLCEmbeddedPlayer: View {
    let url: URL
    /// Where frame grabs land (a project's Screens/ folder). nil hides the button.
    var snapshotDirectory: URL?
    var onSnapshot: ((URL) -> Void)?
    /// Start a whole disc at this title (and optionally chapter) instead of
    /// its menu. Ignored for plain files, which have neither.
    var discTitle: Int?
    var discChapter: Int?
    /// Name a frame grab yourself — the photo flow needs "Performer - Title -
    /// Photo 3.jpg", not the default "<stem> — grab HH.mm.ss.png".
    var snapshotName: (() -> String)?
    /// Reopen this disc at its menu instead of at `discTitle`.
    ///
    /// A closure rather than the player clearing its own title: the title is
    /// part of the MRL, so it is the PARENT that has to forget it and rebuild
    /// the player. The button only appears when somebody passes this, which
    /// keeps the player ignorant of who owns the preview.
    var onPlayWholeDisc: (() -> Void)?

    /// How much transport to show, and where.
    ///
    /// `.standard` is the preview pane's: a strip under the picture with
    /// everything on it, including the disc-menu pad, because a preview of a
    /// whole ISO is largely about driving its menu.
    ///
    /// `.overlay` is for watching ONE scene. The picture goes edge to edge and
    /// the transport sits on it, play/scrub/time/mute and nothing else — no
    /// menu pad, no chapter jump, no frame grab button, no open-in-VLC, all of
    /// which either duplicate a button the sheet already has or steer a disc
    /// that a single scene has no use for. The frame grab moves to right-click,
    /// where it costs no width at all.
    enum Chrome { case standard, overlay }
    var chrome: Chrome = .standard

    @State private var controller = VLCPlayerController()
    // Autoplay (muted) — clicking an ISO or scene starts it right away.
    @State private var started = true
    @AppStorage("mutePreviews") private var mutePreviews = true
    @State private var escalator = SeekEscalator()

    /// One arrow press. Seeking is by SECONDS, not by a slice of the bar: five
    /// seconds is five seconds whether the file is a 90-second trailer or a
    /// two-hour feature, and a fraction of the duration is neither.
    private func nudge(_ direction: Int) -> KeyPress.Result {
        guard started, controller.lengthSeconds > 0 else { return .ignored }
        let step = escalator.step(direction: direction, now: Date())
        let current = Double(controller.position) * controller.lengthSeconds
        let target = min(max(current + step, 0), controller.lengthSeconds)
        controller.seek(to: Float(target / controller.lengthSeconds))
        return .handled
    }

    var body: some View {
        if LibVLC.shared == nil {
            ContentUnavailableView {
                Label("VLC not installed", systemImage: "play.slash")
            } description: {
                Text("Install VLC.app — it is the playback engine for previews.")
            } actions: {
                Button("Open with default app") { NSWorkspace.shared.open(url) }
            }
        } else {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    ZStack {
                        Color.black
                        if started {
                            VLCVideoSurface(controller: controller, url: url, muted: mutePreviews,
                                            discTitle: discTitle, discChapter: discChapter)
                        } else {
                            Button {
                                started = true
                            } label: {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 54))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                            .buttonStyle(.plain)
                            .help("Play (muted by default — Playback settings)")
                        }
                    }
                    // 16:9 black for a scene so the picture spans the sheet at
                    // any shape — 4:3 material pillarboxes inside it, which is
                    // what black is for. The preview pane stays 4:3 because it
                    // sizes a card to its content rather than filling a width.
                    .aspectRatio(chrome == .overlay ? 16 / 9 : 4 / 3, contentMode: .fit)
                    if chrome == .overlay {
                        controls
                            .background(.black.opacity(0.55))
                            .foregroundStyle(.white)
                    }
                }
                // Right-click the picture to keep the frame. It was a button in
                // the strip; on a scene that strip is meant to be four controls
                // wide, and a frame grab is a thing you do TO what you can see.
                .contextMenu {
                    if let snapshotDirectory {
                        Button("Save This Frame to Screens…") {
                            if let saved = controller.snapshot(of: url, to: snapshotDirectory,
                                                               named: snapshotName?()) {
                                onSnapshot?(saved)
                            }
                        }
                        .disabled(!started)
                    }
                }
                if chrome == .standard { controls }
            }
            // Keyboard: ← → seek, space plays/pauses. Focusable so the keys
            // reach here at all, with the focus ring off — a preview showing a
            // blue halo when you click it looks like a bug.
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.leftArrow) { nudge(-1) }
            .onKeyPress(.rightArrow) { nudge(1) }
            .onKeyPress(.space) {
                if started { controller.togglePlay() } else { started = true }
                return .handled
            }
            .onDisappear { controller.shutdown() }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button {
                if started { controller.togglePlay() } else { started = true }
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            Slider(value: Binding(
                get: { Double(controller.position) },
                set: { controller.seek(to: Float($0)) }
            ), in: 0...1)
            .disabled(!started)
            // Position AND length. Alone, the number answers "where am I" but
            // not "how much is left", which is the question you are actually
            // asking while you drag — or while you hold an arrow key, where
            // this is the only feedback there is.
            Text(timeString(controller.lengthSeconds * Double(controller.position))
                 + (controller.lengthSeconds > 0 ? " / \(timeString(controller.lengthSeconds))" : ""))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(chrome == .overlay ? .white.opacity(0.85) : .secondary)
            Button {
                controller.toggleMute()
            } label: {
                Image(systemName: controller.isMuted ? "speaker.slash" : "speaker.wave.2")
            }
            .buttonStyle(.borderless)
            .disabled(!started)
            .help(controller.isMuted ? "Unmute" : "Mute")
            // Whole discs open through libdvdnav, so their menus are live:
            // click them directly in the picture, or drive them from here.
            // (libvlc_navigate_mode_t: 0 activate, 1 up, 2 down, 3 left,
            // 4 right, 5 menu.)
            if controller.hasMenus, chrome == .standard {
                Divider().frame(height: 14)
                // Start the disc over at its own menu. dvdnav takes the title
                // in the MRL, so a preview opened ON a title boots straight
                // into it and never shows the menu that NAMES it — which is
                // the only way to tell a bonus scene from a BTS reel.
                if let onPlayWholeDisc {
                    Button(action: onPlayWholeDisc) {
                        Image(systemName: "opticaldisc")
                    }
                    .buttonStyle(.borderless)
                    .help("Play the whole disc from its menu")
                }
                // Which title the disc is in NOW. Click a menu entry, read the
                // number, and you know what that entry actually is.
                if let title = controller.currentTitle {
                    Text("Title \(title)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button { controller.navigateDVD(5) } label: {
                    Image(systemName: "list.bullet.rectangle.portrait")
                }
                .buttonStyle(.borderless)
                .help("DVD menu")
                ForEach([(1, "chevron.up"), (2, "chevron.down"),
                         (3, "chevron.left"), (4, "chevron.right")], id: \.0) { mode, icon in
                    Button { controller.navigateDVD(UInt32(mode)) } label: {
                        Image(systemName: icon)
                    }
                    .buttonStyle(.borderless)
                }
                Button { controller.navigateDVD(0) } label: {
                    Image(systemName: "return")
                }
                .buttonStyle(.borderless)
                .help("Select")
            }
            if let snapshotDirectory, chrome == .standard {
                Button {
                    if let saved = controller.snapshot(of: url, to: snapshotDirectory,
                                                       named: snapshotName?()) {
                        onSnapshot?(saved)
                    }
                } label: {
                    Image(systemName: "camera")
                }
                .buttonStyle(.borderless)
                .disabled(!started)
                .help("Save the current frame as an image in Screens/")
            }
            if chrome == .standard {
                Button {
                    openInVLCApp(url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help("Open in the VLC app")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func openInVLCApp(_ url: URL) {
        if let vlc = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.videolan.vlc")
            ?? (FileManager.default.fileExists(atPath: "/Applications/VLC.app") ? URL(fileURLWithPath: "/Applications/VLC.app") : nil) {
            NSWorkspace.shared.open([url], withApplicationAt: vlc, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let t = Int(seconds)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }
}

@Observable
final class VLCPlayerController {
    var isPlaying = false
    var isMuted = false
    var position: Float = 0
    var lengthSeconds: Double = 0

    fileprivate var player: LibVLC.Player?
    private var poller: Timer?

    /// DVD-era sources are interlaced — force YADIF 2x (double-rate, full
    /// motion) on them. Ripped scene MKVs/MP4s are left alone.
    private static func isDVDSource(_ url: URL) -> Bool {
        ["iso", "vob"].contains(url.pathExtension.lowercased())
    }

    /// A whole disc — an ISO, or a VIDEO_TS folder. These have menus; a
    /// single VOB does not.
    ///
    /// Three shapes, because this library has all three: the folder IS
    /// VIDEO_TS, the folder CONTAINS a VIDEO_TS, or the folder holds the
    /// VIDEO_TS.IFO loose at its own root. That last one is the `.looseVideoTS`
    /// layout — `Source/VIDEO_TS.IFO`, no VIDEO_TS folder anywhere — and
    /// missing it meant such a disc opened as a plain file, with no menus and
    /// no menu buttons, which reads as "this disc has no menus" rather than
    /// "we didn't recognise it".
    static func isWholeDisc(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "iso" { return true }
        if url.lastPathComponent.uppercased() == "VIDEO_TS" { return true }
        let fm = FileManager.default
        return fm.fileExists(atPath: url.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO").path)
            || fm.fileExists(atPath: url.appendingPathComponent("VIDEO_TS.IFO").path)
    }

    /// DVD menu buttons are shown only when the disc is open through
    /// libdvdnav and this libvlc exposes navigation.
    var hasMenus = false
    /// Which title dvdnav is in right now. Polled with position, because it
    /// changes when a MENU ENTRY is clicked — which is the moment the number
    /// is worth knowing.
    var currentTitle: Int?

    func navigateDVD(_ mode: UInt32) { player?.navigate(mode) }

    func attach(url: URL, view: NSView, muted: Bool,
                discTitle: Int? = nil, discChapter: Int? = nil) {
        shutdown()
        guard let lib = LibVLC.shared else { return }
        // A whole disc (ISO or VIDEO_TS) opens through libdvdnav so its menus
        // work; a lone VOB is just a file.
        let wholeDisc = Self.isWholeDisc(url)
        player = lib.makePlayer(url: url, view: view, asDVD: wholeDisc,
                                discTitle: wholeDisc ? discTitle : nil,
                                discChapter: wholeDisc ? discChapter : nil)
        hasMenus = wholeDisc && (player?.supportsMenus ?? false)
        if Self.isDVDSource(url) {
            player?.setDeinterlace("yadif2x")
        }
        player?.play()
        player?.setMuted(muted)
        isMuted = muted
        isPlaying = true
        // Poll position/length — the minimal C surface has no callbacks.
        poller = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let player = self.player else { return }
            self.position = player.position
            self.lengthSeconds = player.lengthSeconds
            self.isPlaying = player.isPlaying
            if self.hasMenus { self.currentTitle = player.currentTitle }
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player?.setMuted(isMuted)
    }

    func togglePlay() {
        guard let player else { return }
        if player.isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
    }

    func seek(to position: Float) {
        player?.position = position
        self.position = position
    }

    /// Grab the current frame into `directory`. Default name is
    /// "<video stem> — grab HH.mm.ss.png"; `named` overrides it whole (with
    /// extension) for callers that own their naming, like the photo flow.
    func snapshot(of url: URL, to directory: URL, named: String? = nil) -> URL? {
        guard let player else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name: String
        if let named {
            name = named
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH.mm.ss"
            let stem = url.deletingPathExtension().lastPathComponent
            name = "\(stem) — grab \(formatter.string(from: Date())).png"
        }
        let target = directory.appendingPathComponent(name)
        return player.snapshot(to: target.path) ? target : nil
    }

    func shutdown() {
        poller?.invalidate()
        poller = nil
        player?.shutdown()
        player = nil
        isPlaying = false
        position = 0
    }
}

private struct VLCVideoSurface: NSViewRepresentable {
    let controller: VLCPlayerController
    let url: URL
    let muted: Bool
    var discTitle: Int?
    var discChapter: Int?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        // Rounded here, on the layer. SwiftUI's .clipShape does not reach
        // inside an NSViewRepresentable, so the card around this player had
        // rounded corners and the picture inside it had square ones.
        view.layer?.cornerRadius = 6
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        // Attach after the view is in a window so libvlc has a real surface.
        DispatchQueue.main.async {
            controller.attach(url: url, view: view, muted: muted,
                              discTitle: discTitle, discChapter: discChapter)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
