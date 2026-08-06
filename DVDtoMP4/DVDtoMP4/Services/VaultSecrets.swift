import Foundation

// Credentials, inside the vault.
//
// UserDefaults held two live ones in plaintext at
// ~/Library/Preferences/com.dvd2mp4.DVDtoMP4.plist: the Stash API key and the
// remote-access token. Neither is a preference. Somebody logged in as you gets
// your Stash server AND read access to the whole library over the LAN, without
// ever getting past the PIN — which is most of what the vault was built to
// prevent, sitting in the one file the vault cannot hold.
//
// It cannot hold it because the app reads that plist to launch. But NEITHER of
// these is needed that early: Stash sync and LibraryServer both start from
// ContentView.onAppear, and ContentView is not constructed until the vault is
// unlocked. So they move, and the plist keeps what is genuinely a preference.
//
// One small JSON file rather than one file per secret: this is read a handful
// of times per launch, not per frame, and a dictionary is easier to migrate
// into than a directory of names.
enum VaultSecrets {

    private static let fileName = "secrets.json"

    /// Read once per launch, then served from memory. Nothing here changes
    /// behind our back — only this app writes the file — so re-reading it is
    /// pure cost. Cleared when the vault closes, which is what makes a locked
    /// vault actually withhold the token rather than serve a stale copy.
    private static var cache: [String: String]?
    private static let lock = NSLock()

    private static var fileURL: URL? {
        Vault.folder("Secrets")?.appendingPathComponent(fileName)
    }

    static func value(for key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if cache == nil { cache = load() }
        guard let hit = cache?[key], !hit.isEmpty else { return nil }
        return hit
    }

    /// Returns false when there is nowhere to write. Callers must not treat
    /// that as success — a secret that silently failed to save is a secret you
    /// will type again wondering why it did not stick.
    @discardableResult
    static func set(_ value: String?, for key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cache == nil { cache = load() }
        if let value, !value.isEmpty { cache?[key] = value } else { cache?[key] = nil }
        return save()
    }

    /// The vault just closed. Forget everything, or the next read serves a
    /// secret out of a vault that is no longer open.
    static func forget() {
        lock.lock()
        cache = nil
        lock.unlock()
    }

    private static func load() -> [String: String] {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func save() -> Bool {
        guard let fileURL, let cache,
              let data = try? JSONEncoder().encode(cache) else { return false }
        do {
            try data.write(to: fileURL, options: .atomic)
            // Owner-only. Inside an encrypted volume this changes nothing about
            // an attacker's odds, but the file is world-readable WHILE the
            // vault is mounted, which is most of the time the app is running.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Migration

    /// Move a secret out of UserDefaults and into the vault, once.
    ///
    /// Deletes the defaults key ONLY after the vault write succeeds. The other
    /// order loses the secret when the vault is closed, and this is a Stash API
    /// key — recoverable from a file the user keeps, but not from the app.
    @discardableResult
    static func adoptFromDefaults(_ key: String) -> Bool {
        guard Vault.isMounted else { return false }
        guard let legacy = UserDefaults.standard.string(forKey: key), !legacy.isEmpty else {
            return false
        }
        // Already inside and identical: the defaults copy is pure residue.
        if value(for: key) == legacy {
            UserDefaults.standard.removeObject(forKey: key)
            return true
        }
        guard value(for: key) == nil, set(legacy, for: key) else { return false }
        UserDefaults.standard.removeObject(forKey: key)
        return true
    }

    #if DEBUG
    /// Relationships only — no writes, because a self-test that touches the
    /// real vault would either need it open or would create one.
    static func selfTest() {
        // A closed vault has nowhere to put a secret, and must say so rather
        // than report success. The alternative is a key that vanishes on quit
        // and looks like the user mistyped it.
        if !Vault.isMounted {
            assert(fileURL == nil, "no vault means no path to write a secret to")
            assert(set("x", for: "probe") == false,
                   "saving a secret with the vault closed must fail loudly, not silently")
            assert(adoptFromDefaults("probe") == false,
                   "migration cannot run before there is somewhere to migrate into")
            forget()
        }
        // The file lives inside the vault, never beside the app's other data.
        assert(fileName.hasSuffix(".json"))
    }
    #endif
}
