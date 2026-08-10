import SwiftUI

/// Accepts file-open events (`open -a DVDtoMP4 file.iso`, Finder "Open With")
/// and routes them exactly like a drag-and-drop. Opens that arrive before the
/// UI has registered its handler are queued and flushed once it does.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var openHandler: ((URL) -> Void)? {
        didSet {
            guard let handler = openHandler else { return }
            pending.forEach(handler)
            pending.removeAll()
        }
    }
    private static var pending: [URL] = []
    private var duplicateOfPrimary: NSRunningApplication?

    /// Close the vault behind us.
    ///
    /// The whole feature is "encrypted when the app is not running", and a
    /// vault left mounted after the app quits has encrypted precisely nothing
    /// — it is a folder in /Volumes anyone can open. Same reason the artwork
    /// blur resets: the state you want at rest is the safe one.
    func applicationWillTerminate(_ notification: Notification) {
        Vault.unmount()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Artwork starts hidden, EVERY launch. It is not remembered as a
        // preference because the reason it gets turned on is somebody walking
        // in — and the state you want on the next launch is the safe one, not
        // whatever it happened to be when the app last closed. Turning it off
        // is one click in the toolbar; discovering it was left off is not
        // recoverable.
        UserDefaults.standard.set(true, forKey: "blurCovers")

        // Single-instance guard: LSMultipleInstancesProhibited can be raced
        // during launch (e.g. a file-open while the first instance is stuck
        // behind a permission dialog). If another instance already exists,
        // forward anything we were asked to open, then bow out.
        let me = ProcessInfo.processInfo.processIdentifier
        guard let bundleID = Bundle.main.bundleIdentifier,
              let primary = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                  .first(where: { $0.processIdentifier != me }) else { return }
        duplicateOfPrimary = primary
        primary.activate()
        // Grace period so a pending open event can arrive and be forwarded.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let primary = duplicateOfPrimary {
            // Only forward opens to the primary if it is literally this same app
            // on disk — never to some other process that claimed our bundle ID.
            if primary.bundleURL == Bundle.main.bundleURL {
                NSWorkspace.shared.open(urls, withApplicationAt: Bundle.main.bundleURL,
                                        configuration: NSWorkspace.OpenConfiguration())
            }
            return
        }
        for url in urls {
            if let handler = Self.openHandler { handler(url) } else { Self.pending.append(url) }
        }
    }
}

@main
struct DVDtoMP4App: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var viewModel = ConversionViewModel()
    @State private var lock = AppLock.shared

    /// Whether the vault is open. Held as state rather than read from
    /// `Vault.isMounted` in the body: mounting is a filesystem fact and
    /// SwiftUI cannot observe one, so the gate tells us instead.
    @State private var vaultOpen = Vault.isMounted

    /// Set only when the app was launched for headless testing.
    private var automationPort: UInt16? {
        ProcessInfo.processInfo.environment["DVDTOMP4_AUTOMATION_PORT"].flatMap(UInt16.init)
    }

    /// Bring up headless automation at launch.
    ///
    /// This used to hang off a Scene-level `.onChange(of: automationPort,
    /// initial: true)`. `automationPort` reads ProcessInfo and therefore never
    /// changes, and a Scene does not reliably deliver that initial callback —
    /// so the server never started and the documented curl harness was dead.
    /// init() runs exactly once and depends on nothing but the environment.
    init() {
        // Clamp the main window onto the LIVE screen shortly after launch. A
        // display change between sessions — screen sharing's virtual display,
        // a projector, a resolution switch — can leave the restored frame (and
        // the minimum SwiftUI believes) sized for a screen that no longer
        // exists; measured here as a 900x4353 window on a 1512x848 remote
        // display, its content centred thousands of points below the screen.
        // Only fires when the frame genuinely doesn't fit, so a healthy
        // launch is untouched.
        // The Dock shows the house mark even in a build with no icns (an
        // Xcode build without the icon step, a bare swiftc run): rendered at
        // launch from the SAME view that draws it in the app. Skipped when
        // the bundle carries a real icon, which also serves Finder.
        DispatchQueue.main.async {
            if Bundle.main.image(forResource: "AppIcon") == nil {
                let renderer = ImageRenderer(content:
                    HeartDiscView().frame(width: 420, height: 420)
                        .frame(width: 512, height: 512))
                renderer.scale = 2
                if let image = renderer.nsImage {
                    NSApp.applicationIconImage = image
                }
            }
        }
        // Re-asserted a few times because the hosting view recomputes its
        // (wrong) minimum after the first clamp — last writer wins, and the
        // fight self-limits to the first seconds of a launch.
        for delay in [0.8, 1.6, 3.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard let window = NSApp.windows.first(where: { !$0.isSheet && $0.isVisible }),
                      let screen = window.screen ?? NSScreen.main else { return }
                let visible = screen.visibleFrame
                guard window.frame.height > visible.height + 1
                    || window.frame.width > visible.width + 1
                    || !visible.intersects(window.frame) else { return }
                // The app's own floor (ContentView declares 720x520); asserting
                // it here overrides the stale minimum the restored state carried.
                window.minSize = NSSize(width: 720, height: 520)
                window.contentMinSize = NSSize(width: 720, height: 520)
                let width = min(1200, visible.width)
                let height = min(820, visible.height)
                window.setFrame(NSRect(x: visible.midX - width / 2,
                                       y: visible.midY - height / 2,
                                       width: width, height: height), display: true)
            }
        }
        guard let port = automationPort else { return }
        // Headless automation unlocks itself: it is localhost-only and only
        // exists when the launching environment set the variable, which already
        // implies shell access to this account. Gating it behind the PIN would
        // only break the harness.
        AppLock.shared.isUnlocked = true
        let vm = viewModel
        Task { @MainActor in
            vm.loadLibrary()
            AutomationServer.shared.start(port: port, viewModel: vm)
        }
    }

    var body: some Scene {
        // Window (not WindowGroup): exactly one window — no Cmd+N clones, and
        // state restoration can't resurrect a pile of duplicate windows.
        Window("DVD Stash", id: "main") {
            // Two gates, in order, and they answer different questions.
            //
            // The VAULT is "is there any data to show?" — since 2026-08-05
            // every derived thing lives inside it and nothing falls back to
            // plaintext, so a closed vault means an empty app. Its passphrase
            // is the real key and is asked for once per launch.
            //
            // The PIN is "is the person at the keyboard you?" — a screen gate
            // for ⌘⇧L, quick to type, and no longer load-bearing: bypassing it
            // now gets you an app with nothing in it. Opening the vault
            // satisfies it for the session.
            //
            // The library isn't loaded behind either (loadLibrary runs in
            // ContentView's onAppear, which can't fire while gated).
            if !vaultOpen {
                VaultGateView {
                    vaultOpen = true
                    lock.isUnlocked = true
                }
            } else if lock.isUnlocked {
                ContentView()
                    // Covers the library after a minute of nothing. Inside the
                    // lock, not around it — the lock screen has nothing to hide.
                    .idleBlur()
                    .environment(viewModel)
                    .environment(lock)
                    .onAppear {
                    // TEMP DEBUG: dump every window so the 4353-tall mystery
                    // window names itself. Remove after diagnosis.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        for w in NSApp.windows {
                            print("WINDOW: '\(w.title)' frame=\(w.frame) visible=\(w.isVisible) "
                                  + "sheet=\(w.isSheet) min=\(w.contentMinSize) class=\(type(of: w))")
                        }
                    }
                    viewModel.checkDependencies()
                    viewModel.loadLibrary()
                    // Anything that has outlived its 30 days in the bin goes
                    // now, and says so in the log.
                    viewModel.purgeRecycleBins()
                    // Resume serving if it was left on — otherwise the phone
                    // silently stops working after every relaunch.
                    if AppSettings.shared.remoteAccessEnabled {
                        LibraryServer.shared.start(
                            port: UInt16(AppSettings.shared.remoteAccessPort),
                            viewModel: viewModel)
                    }
                    // Headless automation (curl-driven testing): opt-in via env
                    // var, localhost only. See AutomationServer.swift.
                    if let portString = ProcessInfo.processInfo.environment["DVDTOMP4_AUTOMATION_PORT"],
                       let port = UInt16(portString) {
                        AutomationServer.shared.start(port: port, viewModel: viewModel)
                    }
                    let vm = viewModel
                    AppDelegate.openHandler = { url in
                        Task { @MainActor in
                            if ConversionViewModel.droppableVideoExtensions
                                .contains(url.pathExtension.lowercased()) {
                                vm.openSceneEditor(url: url)
                            } else {
                                vm.addJob(from: url)
                            }
                        }
                    }
                }
            } else {
                LockScreenView()
                    .environment(lock)
            }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 900, height: 600)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Lock Library") { lock.lock() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(!lock.isUnlocked)
            }
        }

        // Activity is its own window — open it from the Window menu or ⌘L,
        // park it on any screen, close it when it's noise.
        Window("Activity", id: "activity") {
            ActivityLogView()
                .environment(viewModel)
                .frame(minWidth: 320, minHeight: 280)
        }
        .keyboardShortcut("l")
        .defaultSize(width: 380, height: 520)

        // The queue is its OWN window, not a tab inside Activity. They answer
        // different questions — what the machine is doing, and what it is
        // about to do — and a person watching a rip finish wants both on
        // screen at once, which a tab cannot do.
        Window("Export Queue", id: "queue") {
            ExportQueueWindow()
                .environment(viewModel)
        }
        .keyboardShortcut("e")
        .defaultSize(width: 360, height: 560)

        Settings {
            SettingsView()
                .environment(viewModel)
        }
    }
}
