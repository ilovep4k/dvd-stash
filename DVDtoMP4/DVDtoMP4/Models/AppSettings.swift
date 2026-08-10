import Foundation
import Observation

@Observable
final class AppSettings {

    /// Where the encrypted vault image lives. Empty = the default beside the
    /// app's own data. Its own setting because the whole point is that it can
    /// sit on an external disk and still mount locally.
    var vaultImagePath: String? {
        get { UserDefaults.standard.string(forKey: "vaultImagePath") }
        set { UserDefaults.standard.set(newValue, forKey: "vaultImagePath") }
    }

    /// Cover the library after a minute of no input; one click uncovers it.
    ///
    /// On by default, for the same reason the artwork blur resets every launch:
    /// the state you want when nobody is at the machine is the covered one, and
    /// being wrong about it costs a click. Read by `idleBlur()`; kept here
    /// rather than only in `@AppStorage` so Settings can bind to it like every
    /// other preference.
    var autoHideWhenIdle: Bool {
        get { UserDefaults.standard.object(forKey: "autoHideWhenIdle") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoHideWhenIdle") }
    }

    static let shared = AppSettings()

    // MARK: - MP4 encoding (the last leg)

    /// Queue MP4 encodes automatically the moment a rip finishes.
    ///
    /// Off by default: encoding runs on this Mac and is the slowest thing the
    /// app does, so starting one unasked would hijack the machine right after a
    /// rip. The user opts in.
    var autoEncodeMP4: Bool {
        get { UserDefaults.standard.bool(forKey: "autoEncodeMP4") }
        set { UserDefaults.standard.set(newValue, forKey: "autoEncodeMP4") }
    }


    /// Move a lossless master to the Recycle Bin once its MP4 exists.
    ///
    /// On by default, because a master that has produced its deliverable is
    /// 4-8 GB of finished intermediate — but it is a MOVE, not a delete: it
    /// sits in `<library>/.recycle/` for 30 days and can be restored with one
    /// click, which is the whole reason automatic is safe here. An encoder can
    /// be wrong, and the disc read behind that master is the most expensive
    /// thing in the pipeline.
    var autoBinMasters: Bool {
        get { UserDefaults.standard.object(forKey: "autoBinMasters") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoBinMasters") }
    }

    // MARK: - Remote library (the iOS viewer)

    /// Serve the library to a remote viewer on the LAN. Off by default: this
    /// exposes the whole collection, including cover art, to anything that can
    /// reach this Mac.
    var remoteAccessEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "remoteAccessEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "remoteAccessEnabled") }
    }

    /// Whether the remote viewers may START things (organize, metadata
    /// lookups, queue control) rather than only read.
    ///
    /// Separate from `remoteAccessEnabled` on purpose: read-only is a genuine
    /// safety property — nothing on the LAN can change a byte — and it should
    /// stay available to anyone who wants viewing without control. Both are
    /// behind the same token; this decides what that token is worth.
    var remoteControlEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "remoteControlEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "remoteControlEnabled") }
    }

    var remoteAccessPort: Int {
        get { UserDefaults.standard.object(forKey: "remoteAccessPort") as? Int ?? 8971 }
        set { UserDefaults.standard.set(newValue, forKey: "remoteAccessPort") }
    }

    /// Shared secret the viewer must present. Generated once, on demand, so a
    /// build never ships a default anyone could guess.
    /// In the vault. This token is read access to the entire library over the
    /// LAN; leaving it in the plist made the PIN irrelevant to anyone holding
    /// the laptop.
    ///
    /// Generates on first read AS BEFORE, but only when there is a vault to
    /// keep it in — otherwise it returns empty, and `LibraryServer` refuses
    /// every request rather than serving under a token nobody can revoke.
    var remoteAccessToken: String {
        get {
            if let existing = VaultSecrets.value(for: "remoteAccessToken") { return existing }
            guard Vault.isMounted else { return "" }
            let fresh = Self.freshToken()
            VaultSecrets.set(fresh, for: "remoteAccessToken")
            return fresh
        }
        set { VaultSecrets.set(newValue, for: "remoteAccessToken") }
    }

    static func freshToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Vendored tooling

    /// Optional path to a dvd-to-mp4 checkout supplying the helper scripts
    /// (organize-dvd.zsh, metadata-scraper.py) and the scrapers/ definitions.
    ///
    /// Empty by default. This exists so no developer's checkout location is
    /// baked into source: an Xcode build runs out of DerivedData, where the
    /// repo is nowhere near the .app, and the old code papered over that with a
    /// literal ~/Dev/... path that only ever resolved on one machine.
    var toolsDirectory: String {
        get { UserDefaults.standard.string(forKey: "toolsDirectory") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "toolsDirectory") }
    }

    /// Where to look for vendored tooling, in order: the folder enclosing the
    /// .app (true for a dev build sitting in the repo), then whatever the user
    /// configured. Callers append their own relative path and take the first hit.
    var toolRoots: [URL] {
        var roots = [Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()]
        let configured = toolsDirectory.trimmingCharacters(in: .whitespaces)
        if !configured.isEmpty {
            roots.append(URL(fileURLWithPath: (configured as NSString).expandingTildeInPath))
        }
        return roots
    }

    /// A vendored script, bundle first.
    ///
    /// `toolRoots` only ever resolves for a build sitting inside the checkout.
    /// An Xcode build lives in DerivedData, so "next to the .app" is three
    /// directories of nothing and the fallback is a Tools folder setting that
    /// defaults to empty — which meant Find Metadata and Organize both
    /// dead-ended on "not found" out of the box, blaming a path the user never
    /// chose. The scripts ship inside the app now, the same way the HandBrake
    /// preset does; the roots stay as an override for editing them in place.
    func vendoredScript(_ name: String) -> URL? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent(name)
        let candidates = [bundled].compactMap { $0 }
            + toolRoots.map { $0.appendingPathComponent("organize-dvd-collection/scripts/\(name)") }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - General

    var outputDirectory: URL {
        get {
            if let data = UserDefaults.standard.data(forKey: "outputDirectory"),
               var stale = Optional(false),
               let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale) {
                return url
            }
            return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        }
        set {
            if let data = try? newValue.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(data, forKey: "outputDirectory")
            }
        }
    }

    /// The DVD library root (one project folder per title, organize-dvd-collection
    /// layout). Security-scoped bookmark with a plain-path fallback for the
    /// unsandboxed build-clt.sh builds. nil until the user picks a folder.
    var libraryRoot: URL? {
        get {
            if let data = UserDefaults.standard.data(forKey: "libraryRoot") {
                var stale = false
                if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale) {
                    return url
                }
            }
            if let path = UserDefaults.standard.string(forKey: "libraryRootPath") {
                return URL(fileURLWithPath: path)
            }
            return nil
        }
        set {
            guard let url = newValue else {
                UserDefaults.standard.removeObject(forKey: "libraryRoot")
                UserDefaults.standard.removeObject(forKey: "libraryRootPath")
                return
            }
            if let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(data, forKey: "libraryRoot")
            }
            UserDefaults.standard.set(url.path, forKey: "libraryRootPath")
        }
    }

    /// Multiple library roots — several folders, each holding many titles.
    /// Plain paths (builds are unsandboxed); the legacy single
    /// libraryRoot/libraryRootPath keys are migrated on first read.
    var libraryRoots: [URL] {
        get {
            if let paths = UserDefaults.standard.stringArray(forKey: "libraryRoots"), !paths.isEmpty {
                return paths.map { URL(fileURLWithPath: $0) }
            }
            if let legacy = libraryRoot { return [legacy] }
            return []
        }
        set { UserDefaults.standard.set(newValue.map(\.path), forKey: "libraryRoots") }
    }

    /// Last full scan per library root path — shown in the sidebar and used
    /// purely as information, never to skip a requested rescan.
    var libraryLastScan: [String: Date] {
        get { (UserDefaults.standard.dictionary(forKey: "libraryLastScan") as? [String: Date]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "libraryLastScan") }
    }

    /// Privacy: blur all cover art in the UI (sidebar, grid, detail header)
    /// beyond recognition. The files themselves are untouched.
    var blurCovers: Bool {
        get { UserDefaults.standard.bool(forKey: "blurCovers") }
        set { UserDefaults.standard.set(newValue, forKey: "blurCovers") }
    }

    /// Library sidebar: show collections as single drill-in entries at the
    /// top (on) or flatten every title into one list (off).
    var groupCollections: Bool {
        get { UserDefaults.standard.object(forKey: "groupCollections") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "groupCollections") }
    }

    /// Playback: previews start muted (toggle sound from the player controls).
    var mutePreviews: Bool {
        get { UserDefaults.standard.object(forKey: "mutePreviews") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "mutePreviews") }
    }

    var autoStartOnDrop: Bool {
        get { UserDefaults.standard.object(forKey: "autoStartOnDrop") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoStartOnDrop") }
    }

    /// Route metadata page fetches through the persistent hidden browser
    /// session (real fingerprint + stored challenge cookies). Off = legacy
    /// direct URLSession requests, which challenge walls now tend to 403.
    var browserFetch: Bool {
        // Falls back to the old key so a user who deliberately turned this OFF
        // isn't silently flipped back on by the rename (the key was
        // "iafdBrowserFetch"). Writing only the new key lets the old one age
        // out; reading both keeps the stored opt-out honoured meanwhile.
        get {
            UserDefaults.standard.object(forKey: "browserFetch") as? Bool
                ?? UserDefaults.standard.object(forKey: "iafdBrowserFetch") as? Bool
                ?? true
        }
        set { UserDefaults.standard.set(newValue, forKey: "browserFetch") }
    }

    /// The plugins repo — "owner/repo", a github.com URL, or a /tree/…
    /// folder URL. Empty means not configured: the product ships with no
    /// scrapers and no opinion about where they come from.
    var pluginSource: String {
        get { UserDefaults.standard.string(forKey: "pluginSource") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "pluginSource") }
    }

    var cleanupTempFiles: Bool {
        get { UserDefaults.standard.object(forKey: "cleanupTempFiles") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "cleanupTempFiles") }
    }

    // There is deliberately no `concurrentJobs` here. A stepper offering 1...4
    // sat in Settings for months, wrote this key, and NOTHING read it — the
    // queue drains one job at a time by design (see `processQueue`, which was
    // made strictly serial after a burst of addJob calls spawned dozens of
    // simultaneous encodes). A control that cannot answer "does this mean
    // thumbnails or exports?" because the answer is "neither" is worse than no
    // control. If parallelism is ever wanted, the one place it would pay is
    // the MP4 backlog — and that wants its own explicit setting, not a
    // resurrected number nothing honours.

    /// Run HandBrakeCLI at reduced priority so the rest of the machine keeps
    /// getting CPU first. Encoding still uses idle cores at full speed.
    var lowPriorityEncoding: Bool {
        get { UserDefaults.standard.object(forKey: "lowPriorityEncoding") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "lowPriorityEncoding") }
    }

    // MARK: - Encoding

    var crfQuality: Int {
        get { UserDefaults.standard.object(forKey: "crfQuality") as? Int ?? 18 }
        set { UserDefaults.standard.set(newValue, forKey: "crfQuality") }
    }

    var encodingPreset: String {
        get { UserDefaults.standard.string(forKey: "encodingPreset") ?? "slow" }
        set { UserDefaults.standard.set(newValue, forKey: "encodingPreset") }
    }

    var audioBitrate: Int {
        get { UserDefaults.standard.object(forKey: "audioBitrate") as? Int ?? 192 }
        set { UserDefaults.standard.set(newValue, forKey: "audioBitrate") }
    }

    var deinterlaceEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "deinterlaceEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "deinterlaceEnabled") }
    }

    var deinterlaceFilter: String {
        get { UserDefaults.standard.string(forKey: "deinterlaceFilter") ?? "bwdif" }
        set { UserDefaults.standard.set(newValue, forKey: "deinterlaceFilter") }
    }

    /// Use QTGMC (VapourSynth) for high-quality deinterlacing when available.
    /// QTGMC doubles frame rate: 480i @ 29.97fps → 480p @ 59.94fps
    var useQTGMC: Bool {
        get { UserDefaults.standard.object(forKey: "useQTGMC") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "useQTGMC") }
    }

    /// QTGMC quality preset: Fast, Medium, Slow (default)
    var qtgmcPreset: String {
        get { UserDefaults.standard.string(forKey: "qtgmcPreset") ?? "Slow" }
        set { UserDefaults.standard.set(newValue, forKey: "qtgmcPreset") }
    }

    // MARK: - HandBrake (DVD rip engine)

    /// Path to the HandBrake UserPresets.json to import. Resolution order:
    /// explicit user setting → the copy bundled in the app (works for any
    /// fresh clone) → a checkout under `toolRoots`.
    ///
    /// Empty when none of those exist, which surfaces as HandBrake's own
    /// "preset file not found" rather than a silently wrong encode.
    var handBrakePresetFile: String {
        get {
            if let explicit = UserDefaults.standard.string(forKey: "handBrakePresetFile") {
                return explicit
            }
            if let bundled = Bundle.main.path(forResource: "UserPresets", ofType: "json") {
                return bundled
            }
            for root in toolRoots {
                let candidate = root.appendingPathComponent("handbrake/UserPresets.json")
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate.path }
            }
            return ""
        }
        set { UserDefaults.standard.set(newValue, forKey: "handBrakePresetFile") }
    }

    /// Name of the preset inside the imported file to encode with.
    var handBrakePresetName: String {
        get { UserDefaults.standard.string(forKey: "handBrakePresetName") ?? "DVD TO MP4 final" }
        set { UserDefaults.standard.set(newValue, forKey: "handBrakePresetName") }
    }

    /// Use bwdif bob deinterlacing (fast) instead of the preset's eedi2bob
    /// (~10x slower). Clean 59.94fps output; slightly softer on fine diagonals.
    var fastDeinterlace: Bool {
        get { UserDefaults.standard.object(forKey: "fastDeinterlace") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "fastDeinterlace") }
    }

    /// Hardware/alternate encoder override passed as `-e` (e.g. "vt_h264" for
    /// Apple VideoToolbox, "nvenc_h264", "qsv_h264"). Empty = the preset's
    /// x264 — best quality-per-bit for DVD-res archival; hardware encoders
    /// trade some quality for large speed gains. No UI yet; set with:
    ///   defaults write <bundle-id> videoEncoderOverride vt_h264
    var videoEncoderOverride: String {
        get { UserDefaults.standard.string(forKey: "videoEncoderOverride") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "videoEncoderOverride") }
    }

    // MARK: - Cataloguing (post-rip: sheets, scenes, menus, photos)
    // Keys are shared verbatim with catalog.sh, which reads them via
    // `defaults read com.dvd2mp4.DVDtoMP4 <key>`. All default on.

    private func catFlag(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    var catalogueContactSheets: Bool {
        get { catFlag("catalogueContactSheets") }
        set { UserDefaults.standard.set(newValue, forKey: "catalogueContactSheets") }
    }
    var catalogueScenes: Bool {
        get { catFlag("catalogueScenes") }
        set { UserDefaults.standard.set(newValue, forKey: "catalogueScenes") }
    }
    var cataloguePhotos: Bool {
        get { catFlag("cataloguePhotos") }
        set { UserDefaults.standard.set(newValue, forKey: "cataloguePhotos") }
    }
    var catalogueMenus: Bool {
        get { catFlag("catalogueMenus") }
        set { UserDefaults.standard.set(newValue, forKey: "catalogueMenus") }
    }
    var catalogueMenuVideo: Bool {
        get { catFlag("catalogueMenuVideo") }
        set { UserDefaults.standard.set(newValue, forKey: "catalogueMenuVideo") }
    }
    var catalogueMenuSeconds: Int {
        get { UserDefaults.standard.object(forKey: "catalogueMenuSeconds") as? Int ?? 12 }
        set { UserDefaults.standard.set(newValue, forKey: "catalogueMenuSeconds") }
    }

    // MARK: - Advanced

    var sceneDetectionEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "sceneDetectionEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sceneDetectionEnabled") }
    }

    var minTitleDuration: Int {
        // 30s keeps bonus titles (photo slideshows, short BTS) while still
        // dropping FBI-warning / logo stub titles.
        get { UserDefaults.standard.object(forKey: "minTitleDuration") as? Int ?? 30 }
        set { UserDefaults.standard.set(newValue, forKey: "minTitleDuration") }
    }

    var keepMenuVideo: Bool {
        get { UserDefaults.standard.object(forKey: "keepMenuVideo") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepMenuVideo") }
    }

    var extractSubtitles: Bool {
        get { UserDefaults.standard.object(forKey: "extractSubtitles") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "extractSubtitles") }
    }

    var keepDiscImages: Bool {
        get { UserDefaults.standard.object(forKey: "keepDiscImages") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepDiscImages") }
    }

    var showStatusBar: Bool {
        get { UserDefaults.standard.object(forKey: "showStatusBar") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showStatusBar") }
    }

    // MARK: - Stash Integration

    /// Stash server URL (e.g., `http://10.0.0.114:9998`). Stored as string, optional.
    var stashURL: String {
        get { UserDefaults.standard.string(forKey: "stashURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "stashURL") }
    }

    /// Stash API key (JWT token). Stored in UserDefaults, not the Keychain.
    /// Same reasoning as AppLock.swift documents: Keychain ACL is bound to the
    /// code signature and breaks on every locally-signed rebuild. UserDefaults
    /// persists across rebuilds. Trade-off: UserDefaults is less secure than
    /// Keychain, but rebuild compatibility wins — the alternative is hand-pasting
    /// the key every time.
    /// In the vault, not the plist. A credential is not a preference — anyone
    /// logged in as you could read this one straight out of
    /// ~/Library/Preferences and own the Stash server, PIN or no PIN.
    var stashAPIKey: String {
        get { VaultSecrets.value(for: "stashAPIKey") ?? "" }
        set { VaultSecrets.set(newValue, for: "stashAPIKey") }
    }

    // MARK: - Quality Labels

    static func qualityLabel(for crf: Int) -> String {
        switch crf {
        case 0...15:  "Visually Lossless"
        case 16...18: "Very High"
        case 19...22: "High (Recommended)"
        case 23...28: "Medium"
        case 29...35: "Low"
        default:      "Very Low"
        }
    }

    static let presets = ["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow", "slower", "veryslow"]
    static let audioBitrates = [128, 192, 256, 320]
    static let deinterlaceFilters = ["bwdif", "yadif"]
    static let qtgmcPresets = ["Fast", "Medium", "Slow"]
}
