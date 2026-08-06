import SwiftUI
import Observation

/// Cover the library after a minute of nothing, and clear it on the next input.
///
/// This is the middle setting between the two that already exist. The artwork
/// blur hides pictures while you keep working; the PIN lock puts the whole app
/// away and costs four digits to come back from. Neither covers the actual
/// case — you got up, and the screen is still showing the library to the room.
///
/// So: everything goes, one click brings it back, nothing is typed. It is a
/// screen cover, not a lock, and it is deliberately not sold as security —
/// anything that matters is behind `AppLock` and `Vault`.
extension View {
    func idleBlur() -> some View { modifier(IdleBlur()) }
}

/// Internal rather than private only so `run-selftests.sh`'s generated driver
/// can reach `selfTest()`. Use `idleBlur()`.
struct IdleBlur: ViewModifier {
    /// On by default: the state you want when you walk away is the covered
    /// one, and the cost of being wrong is one click. Same reasoning as the
    /// artwork blur resetting on every launch.
    @AppStorage("autoHideWhenIdle") private var enabled = true

    /// A CLASS, and this is the whole lesson of the first version.
    ///
    /// The event monitor is a long-lived escaping closure installed once. A
    /// closure capturing `@State` on a ViewModifier captures a COPY of the
    /// struct: reads come back stale and writes land in a box the live view is
    /// not reading. The first cut of this file did exactly that, and the
    /// consequence was not a wrong pixel — the cover went up, `hidden = false`
    /// went nowhere, and the monitor swallowed every click in the window
    /// forever. The app drew perfectly, sat at 0% CPU, and was deaf.
    ///
    /// A reference type is captured by identity, so the closure and the view
    /// read and write the same properties.
    @State private var watcher = IdleWatcher()

    func body(content: Content) -> some View {
        content
            .blur(radius: watcher.hidden ? 34 : 0)
            .overlay { if watcher.hidden { cover } }
            .animation(.easeOut(duration: 0.25), value: watcher.hidden)
            .onAppear { watcher.start() }
            .onDisappear { watcher.stop() }
            .task(id: enabled) {
                watcher.enabled = enabled
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(IdleWatcher.checkSeconds))
                    guard !Task.isCancelled else { return }
                    watcher.tick()
                }
            }
    }

    /// The cover is a real view, on top, and that is deliberately how the click
    /// stops here rather than reaching the button underneath. The alternative —
    /// having the event monitor swallow it — is what wedged the app, and it can
    /// only ever fail one way: badly. A view that fails to hit-test just lets a
    /// click through.
    private var cover: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(.secondary)
                    Text("Hidden")
                        .font(.title2.weight(.semibold))
                    Text("Click anywhere to show the library")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { watcher.show() }
            .transition(.opacity)
    }

    #if DEBUG
    static func selfTest() { IdleWatcher.selfTest() }
    #endif
}

/// Watches for "nobody is here" and owns the cover.
@Observable
final class IdleWatcher {
    var hidden = false
    var enabled = true

    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var monitor: Any?

    static let idleSeconds: TimeInterval = 60
    /// Coarser than the timeout on purpose — this wakes up all day.
    static let checkSeconds: TimeInterval = 2

    private static let watched: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .keyDown, .scrollWheel,
    ]

    func start() {
        guard monitor == nil else { return }
        lastActivity = Date()
        // OBSERVE ONLY. It always returns the event.
        //
        // The first version returned nil for the click that uncovered the
        // window, so uncovering did not also press whatever was underneath.
        // That is a real nicety and it is not worth what it costs: a monitor
        // that returns nil is the app's input pipe, and any bug in deciding
        // WHEN makes the whole app unresponsive with no way back but Force
        // Quit. The overlay below already stops the click by being on top.
        monitor = NSEvent.addLocalMonitorForEvents(matching: Self.watched) { [weak self] event in
            self?.poke()
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Somebody is here.
    func poke() {
        lastActivity = Date()
        if hidden { hidden = false }
    }

    func show() { poke() }

    /// One poll. Hides when it should — and also UNHIDES on recent activity,
    /// which is the second way out: if the monitor ever stops delivering, the
    /// cover still lifts within `checkSeconds` of the next thing you do. One
    /// escape route from a full-window cover is not enough.
    func tick() {
        let now = Date()
        if Self.shouldHide(now: now, lastActivity: lastActivity,
                           enabled: enabled, alreadyHidden: hidden) {
            hidden = true
        } else if hidden, !enabled || now.timeIntervalSince(lastActivity) < Self.idleSeconds {
            hidden = false
        }
    }

    /// Pure, so the decision can be tested without a run loop or a clock.
    static func shouldHide(now: Date, lastActivity: Date,
                           enabled: Bool, alreadyHidden: Bool) -> Bool {
        guard enabled, !alreadyHidden else { return false }
        return now.timeIntervalSince(lastActivity) >= idleSeconds
    }

    #if DEBUG
    /// Relationships, not strings. The fourth case is the one that matters:
    /// turning the setting off must be able to lift a cover that is already up,
    /// or the feature can trap the person trying to disable it.
    static func selfTest() {
        let now = Date()
        let stale = now.addingTimeInterval(-(idleSeconds + 1))
        let fresh = now.addingTimeInterval(-1)

        assert(shouldHide(now: now, lastActivity: stale, enabled: true, alreadyHidden: false),
               "past the timeout with the setting on is the whole feature")
        assert(!shouldHide(now: now, lastActivity: fresh, enabled: true, alreadyHidden: false),
               "recent activity must never hide")
        assert(!shouldHide(now: now, lastActivity: stale, enabled: false, alreadyHidden: false),
               "disabled means disabled, however long the machine has been idle")
        assert(!shouldHide(now: now, lastActivity: stale, enabled: true, alreadyHidden: true),
               "already hidden is not a reason to hide again")

        // And the way back out, through the same object the monitor touches.
        let watcher = IdleWatcher()
        watcher.hidden = true
        watcher.poke()
        assert(!watcher.hidden, "any input must lift the cover — this is the only way back")

        watcher.hidden = true
        watcher.enabled = false
        watcher.tick()
        assert(!watcher.hidden, "turning the setting off must lift a cover already up")
    }
    #endif
}
