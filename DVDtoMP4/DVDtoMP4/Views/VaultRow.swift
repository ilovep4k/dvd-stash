import SwiftUI

// The vault, from Settings: what state it is in, and what is still sitting
// outside it in the clear.
//
// Creating and opening moved to `VaultGateView`, which owns the window at
// launch — the vault is the door now, not a preference. What is left here is
// the part that belongs in Settings: the migration, which moves user data and
// therefore shows you exactly what it will touch first.
//
// There is deliberately NO "Lock Vault" button any more. Closing the vault
// under a running app leaves every derived path nil — no faces, no thumbnails,
// no scan cache — which looks like the app broke rather than like it locked.
// The vault closes when the app quits, and ⌘⇧L is the thing you actually want
// mid-session.
struct VaultRow: View {
    /// Recomputed on appearance rather than observed: mounting happens outside
    /// this app's knowledge (Disk Utility, a reboot, ejecting).
    @State private var mounted = Vault.isMounted
    @State private var items: [VaultMigration.Item] = []
    @State private var scanning = false
    @State private var busy = false
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: mounted ? "lock.open.fill" : "lock.fill")
                    .foregroundStyle(mounted ? .green : .secondary)
                Text(mounted ? "Vault open" : "Vault closed")
                    .font(.callout)
                Spacer()
                if scanning || busy { ProgressView().controlSize(.small) }
            }

            // WHERE it is: the vault is one portable file holding every disc
            // read this Mac has already paid for (chapter frames, scene
            // stills, scrubs). Knowing its location is what makes backing it
            // up or carrying it to the next machine a Finder operation.
            HStack(spacing: 8) {
                Text(abbreviatedImagePath)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Vault.imageURL])
                }
                .buttonStyle(.link)
                .font(.caption2)
                .disabled(!Vault.exists)
            }
            // Switching and exporting live on the UNLOCK screen deliberately:
            // the vault is closed there, and an export of a mounted vault can
            // be silently corrupt. Quit and reopen to reach them.
            Text("To export a verified copy or switch to a vault from another Mac, "
                 + "quit and reopen — both live on the unlock screen, where the "
                 + "vault is safely closed.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            if mounted {
                if items.isEmpty {
                    Label(scanning ? "Checking…" : "Nothing left in the clear",
                          systemImage: scanning ? "hourglass" : "checkmark.seal")
                        .font(.caption)
                        .foregroundStyle(scanning ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.green))
                } else {
                    migrationPreview
                }
            }

            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(failed ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Said plainly, because the alternative is somebody believing the
            // opposite. The films are on the NAS under descriptive names; no
            // amount of encrypting this Mac's thumbnails changes that. If the
            // library share auto-mounts with a saved credential, that is the
            // door — not this.
            Text("Covers this Mac's data only. Your films sit on the library under names "
                 + "that describe them; a saved share password is what decides who reads those.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: refresh)
    }

    private var migrationPreview: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Still readable in Application Support")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
            ForEach(items) { item in
                HStack(spacing: 6) {
                    Text(item.label)
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text("\(item.files) file\(item.files == 1 ? "" : "s") · "
                         + VaultMigration.describe(bytes: item.bytes))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Move Into Vault") { migrate() }
                    .disabled(busy)
                Text("Copied in, checked, then the plaintext is deleted. Nothing is "
                     + "removed until its copy matches file for file and byte for byte.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var abbreviatedImagePath: String {
        let path = Vault.imageURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func refresh() {
        mounted = Vault.isMounted
        guard mounted else { items = []; return }
        scanning = true
        Task.detached(priority: .utility) {
            let plan = VaultMigration.plan()
            await MainActor.run {
                items = plan
                scanning = false
            }
        }
    }

    private func migrate() {
        busy = true
        message = nil
        let work = items
        Task.detached(priority: .utility) {
            let result = VaultMigration.run(work)
            await MainActor.run {
                busy = false
                failed = !result.failed.isEmpty
                message = result.failed.isEmpty
                    ? "Moved \(result.moved.count) item(s), "
                      + "\(VaultMigration.describe(bytes: result.bytes)). "
                      + "Application Support is clean."
                    : "Moved \(result.moved.count), could not move: "
                      + result.failed.joined(separator: ", ")
                      + ". Those are still in the clear and still intact."
                refresh()
            }
        }
    }
}
