import Foundation

// The DVD Vault: the app's own data, local and encrypted.
//
// Two requirements that looked opposed until you pick the right mechanism.
//
// FAST. Measured on this library: a stat costs ~4-5 ms on the NAS and ~0.05 ms
// locally, and this app asks thousands of tiny questions to draw one page.
// Putting the derived data on the NAS made the app unusable, and no amount of
// caching fixes a hundredfold gap on first read.
//
// PRIVATE. Not a browsable pile of JPEGs, filenames and logs in Application
// Support. FileVault covers a stolen or powered-off Mac and nothing else —
// anyone sitting at the unlocked machine can read the lot.
//
// An encrypted sparsebundle answers both, and answers them with the operating
// system rather than with our own crypto. Mounted, it is an ordinary fast local
// APFS volume, so every existing code path works untouched — which matters
// enormously here, because this app hands file PATHS to ffmpeg, HandBrake,
// makemkvcon, a Python scraper and NSImage. Per-file encryption in app code
// would mean decrypting to a temp file for each of those, which puts the
// plaintext back on disk and adds a copy to every read.
//
// Unmounted, it is one opaque file. Nothing to browse, nothing to index,
// nothing to recover without the passphrase, and one artefact to back up or
// carry to another machine.
//
// See docs/adr/0002-encrypted-vault.md.
enum Vault {

    /// Where the image itself lives. Its own setting, because the whole point
    /// is that it can sit anywhere — an external disk, a synced folder — while
    /// still mounting locally.
    static var imageURL: URL {
        if let custom = AppSettings.shared.vaultImagePath, !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DVDtoMP4/DVD Vault.sparsebundle")
    }

    /// The volume name, and so the mount point: /Volumes/<name>.
    static let volumeName = "DVD Vault"

    static var mountPoint: URL { URL(fileURLWithPath: "/Volumes/\(volumeName)", isDirectory: true) }

    static var exists: Bool { FileManager.default.fileExists(atPath: imageURL.path) }

    /// Mounted AND ours. A folder called /Volumes/DVD Vault that we did not
    /// mount would otherwise look like a vault and silently take writes.
    ///
    /// Answered from memory for a second at a time, because this is now on the
    /// hot path: every derived path in the app resolves through `folder(_:)`,
    /// and `PerformerStore.headshotURL` asks once per cast member per render.
    /// Two `stat`s each × twenty faces × every redraw is the shape of problem
    /// CLAUDE.md warns about, even at local-disk prices.
    ///
    /// ponytail: a 1 s TTL, not a permanent memo. A permanent one would keep
    /// handing out /Volumes/DVD Vault/... after somebody ejected the image in
    /// Disk Utility — and writes would then land in an ordinary folder of that
    /// name, in the clear, looking exactly like success. That is the single
    /// failure this whole design exists to prevent, so it is worth two stats a
    /// second to keep checking. Our own mount/unmount invalidate immediately.
    static var isMounted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let cached = mountedAt, Date().timeIntervalSince(cached.checked) < 1 {
            return cached.mounted
        }
        var isDirectory: ObjCBool = false
        let answer = FileManager.default.fileExists(atPath: mountPoint.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
            && FileManager.default.fileExists(atPath: stampURL.path)
        mountedAt = (answer, Date())
        if !answer { ensured.removeAllObjects() }
        return answer
    }

    private static var mountedAt: (mounted: Bool, checked: Date)?
    private static let stateLock = NSLock()
    /// Folders whose `createDirectory` has already been paid for this mount.
    private static let ensured = NSMutableSet()

    /// Anything we do ourselves invalidates the cached answer at once — a
    /// second of staleness is fine for an external eject and not fine for a
    /// mount we just performed.
    private static func forgetState() {
        stateLock.lock()
        mountedAt = nil
        ensured.removeAllObjects()
        stateLock.unlock()
    }

    private static var stampURL: URL { mountPoint.appendingPathComponent(".dvd-vault") }

    /// Somewhere to put app data, or nil when there is no vault to put it in.
    ///
    /// nil is the important case. Since 2026-08-05 NOTHING falls back to
    /// Application Support — `LibraryStore.fast` used to, which quietly made
    /// the whole feature optional. A vault that fails to mount and silently
    /// writes in the clear defeats the entire point.
    static func folder(_ name: String) -> URL? {
        guard isMounted else { return nil }
        let url = mountPoint.appendingPathComponent(name, isDirectory: true)
        stateLock.lock()
        let isNew = !ensured.contains(name)
        if isNew { ensured.add(name) }
        stateLock.unlock()
        if isNew {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    // MARK: - Making and opening one

    enum VaultError: LocalizedError {
        case hdiutil(String)
        case alreadyExists
        case noVault

        var errorDescription: String? {
            switch self {
            case .hdiutil(let detail): return detail
            case .alreadyExists:       return "There is already a vault at that location."
            case .noVault:             return "No vault has been created yet."
            }
        }
    }

    /// Create the image. AES-256, APFS, sparse so it grows with what is in it.
    ///
    /// The passphrase goes in on stdin, never in the argument list — arguments
    /// are visible to every process on the machine via `ps`.
    static func create(passphrase: String) throws {
        guard !exists else { throw VaultError.alreadyExists }
        try? FileManager.default.createDirectory(
            at: imageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try run(["hdiutil", "create",
                 "-type", "SPARSEBUNDLE",
                 "-fs", "APFS",
                 "-encryption", "AES-256",
                 "-stdinpass",
                 "-volname", volumeName,
                 // A ceiling, not an allocation: a sparsebundle occupies what
                 // it holds. 200 GB is far more than faces and thumbnails will
                 // ever need and costs nothing to declare.
                 "-size", "200g",
                 imageURL.path],
            stdin: passphrase)
        try mount(passphrase: passphrase)
        // Stamp it, so `isMounted` can tell our volume from a folder that
        // happens to share the name.
        try? Data("DVD Vault\n".utf8).write(to: stampURL)
        forgetState()
    }

    static func mount(passphrase: String) throws {
        guard exists else { throw VaultError.noVault }
        guard !isMounted else { return }
        try run(["hdiutil", "attach", imageURL.path,
                 "-stdinpass",
                 // No Finder window, no Spotlight index, no Time Machine
                 // wandering in. The point is that it is the app's store, not
                 // a disk somebody browses.
                 "-nobrowse",
                 "-noidme",
                 "-mountpoint", mountPoint.path],
            stdin: passphrase)
        try? Data("DVD Vault\n".utf8).write(to: stampURL)
        forgetState()
    }

    /// Copy the vault image to `destination` and VERIFY the copy — file count
    /// and total bytes must match — before reporting success. The vault is a
    /// directory bundle of band files, so a torn copy looks complete in
    /// Finder; the verify is what makes "exported" mean something. Refuses
    /// while mounted: hdiutil holds the bands open and a copy taken mid-write
    /// is a corrupt vault that opens fine on THIS machine and never again.
    static func export(to destination: URL) throws {
        struct ExportError: LocalizedError {
            let message: String
            var errorDescription: String? { message }
        }
        guard exists else { throw ExportError(message: "There is no vault to export yet.") }
        guard !isMounted else {
            throw ExportError(message: "Close the vault first — a copy taken while "
                              + "it is mounted can be silently corrupt.")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            throw ExportError(message: "Something already exists at \(destination.path).")
        }
        try FileManager.default.copyItem(at: imageURL, to: destination)
        let original = try tally(imageURL)
        let copy = try tally(destination)
        guard original == copy else {
            try? FileManager.default.removeItem(at: destination)
            throw ExportError(message: "The copy did not verify (\(copy.files) files / "
                              + "\(copy.bytes) bytes vs \(original.files) / \(original.bytes)) "
                              + "— it was removed. Try again.")
        }
    }

    /// Files and bytes under a bundle, for the export verify.
    private static func tally(_ root: URL) throws -> (files: Int, bytes: Int64) {
        var files = 0
        var bytes: Int64 = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys)
        while let item = walk?.nextObject() as? URL {
            let values = try item.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true {
                files += 1
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        return (files, bytes)
    }

    /// Close it. Called on quit — an app that leaves the vault mounted after it
    /// exits has encrypted nothing in practice.
    static func unmount() {
        guard isMounted else { return }
        try? run(["hdiutil", "detach", mountPoint.path, "-quiet"], stdin: nil)
        forgetState()
        // Secrets are held in memory once read. A closed vault that goes on
        // serving the Stash key from a cache has not closed anything.
        VaultSecrets.forget()
    }

    @discardableResult
    private static func run(_ arguments: [String], stdin: String?) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let input = Pipe()
        process.standardInput = input
        try process.run()
        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
        }
        try? input.fileHandleForWriting.close()
        // Drained BEFORE waiting. hdiutil's output is small, but a pipe nobody
        // reads fills at 64 KB and deadlocks the child — the same way the
        // cadence probe hung for an hour.
        let out = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        let err = (try? errors.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: err.isEmpty ? out : err, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw VaultError.hdiutil(detail.isEmpty
                                     ? "hdiutil failed (\(process.terminationStatus))" : detail)
        }
        return String(decoding: out, as: UTF8.self)
    }
}

#if DEBUG
extension Vault {
    static func selfTest() {
        // The rule the whole feature rests on: no vault means nil, never a
        // path. A caller that got a path when the vault was closed would write
        // plaintext into /Volumes/DVD Vault as an ordinary folder — encrypting
        // nothing, and looking exactly like it had worked.
        if !isMounted {
            assert(folder("Performers") == nil,
                   "a closed vault must hand out nowhere to write")
            // Twice, because `folder` now memoises which directories it has
            // already created. That memo must never become a way to get a path
            // out of a closed vault — the mount check comes first, every call.
            assert(folder("Performers") == nil,
                   "the created-folders memo must not survive as a path source")
            forgetState()
            assert(folder("Performers") == nil,
                   "and forgetting state must not conjure one either")
        }
        // The mount point is derived from the volume name, so the two can never
        // drift apart and leave `isMounted` checking a different path than
        // `mount` creates.
        assert(mountPoint.lastPathComponent == volumeName)

        // Portability rests on ONE setting: a custom vaultImagePath must be
        // exactly where imageURL points, and clearing it must restore the
        // default — or "Use Existing Vault…" silently opens the wrong file.
        let saved = AppSettings.shared.vaultImagePath
        AppSettings.shared.vaultImagePath = "/tmp/Elsewhere.sparsebundle"
        assert(imageURL.path == "/tmp/Elsewhere.sparsebundle",
               "a custom vault path must be honoured verbatim")
        AppSettings.shared.vaultImagePath = saved
        assert(saved == nil || imageURL.path == saved,
               "restoring the setting must restore the location")

        // Export verifies or removes: a destination that already exists is
        // refused, and (exercised with a scratch bundle) count+bytes must
        // match or the partial copy is deleted. The scratch test only runs
        // when a real vault is absent, to avoid touching one.
        if !exists {
            let fm = FileManager.default
            let scratchSource = fm.temporaryDirectory
                .appendingPathComponent("vault-selftest-src.sparsebundle")
            let scratchCopy = fm.temporaryDirectory
                .appendingPathComponent("vault-selftest-copy.sparsebundle")
            try? fm.removeItem(at: scratchSource)
            try? fm.removeItem(at: scratchCopy)
            try? fm.createDirectory(at: scratchSource, withIntermediateDirectories: true)
            try? Data("band".utf8).write(to: scratchSource.appendingPathComponent("bands"))
            AppSettings.shared.vaultImagePath = scratchSource.path
            defer {
                AppSettings.shared.vaultImagePath = saved
                try? fm.removeItem(at: scratchSource)
                try? fm.removeItem(at: scratchCopy)
            }
            do {
                try export(to: scratchCopy)
                let copied = try? String(contentsOf: scratchCopy.appendingPathComponent("bands"),
                                         encoding: .utf8)
                assert(copied == "band", "the exported copy must carry the bytes")
            } catch {
                assertionFailure("a clean export must succeed: \(error)")
            }
            do {
                try export(to: scratchCopy)
                assertionFailure("exporting onto an existing destination must refuse")
            } catch {}
        }
        assert(mountPoint.path.hasPrefix("/Volumes/"))
        // A sparsebundle, not a .dmg: it grows on demand and syncs in bands
        // rather than as one enormous file.
        assert(imageURL.pathExtension == "sparsebundle", imageURL.path)
    }
}
#endif
