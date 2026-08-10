import SwiftUI

// The gate in front of the gate.
//
// Nothing this app derives about the collection exists outside the vault any
// more — faces, chapter frames, scene stills, logs, the scan cache, the Stash
// key, the remote token. So the vault is not a setting, it is the door: with
// it closed there is no library to draw, and the honest thing is to say so
// rather than show an empty window.
//
// Two secrets, on purpose (see ADR 0002). This passphrase is the real key and
// is asked for ONCE per launch. The 4-digit PIN keeps working for ⌘⇧L inside
// that session, while the vault stays mounted — so the long thing is typed
// once a day and the quick thing as often as you like. That split is what
// makes a strong passphrase tolerable, and it is why the PIN staying weak is
// no longer a problem: bypassing it now gets you an app with nothing in it.
struct VaultGateView: View {
    /// Called once the vault is open. The app swaps this screen for the
    /// library; it does NOT poll `Vault.isMounted`, because mounting is a
    /// filesystem fact and SwiftUI cannot observe one.
    let onOpen: () -> Void

    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var busy = false
    @State private var error: String?
    @State private var creating = !Vault.exists
    @FocusState private var focused: Field?

    private enum Field { case passphrase, confirm }

    /// Long enough that guessing it offline is not a weekend. The PIN is four
    /// digits — ten thousand tries — which is fine for a screen gate and
    /// useless as a key, and this is the key.
    private static let minimumLength = 8

    var body: some View {
        VStack(spacing: 16) {
            SpinningDiscOrLock(busy: busy)
            Text(creating ? "Create your vault" : "Open your vault")
                .font(.title2.bold())
            Text(blurb)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                SecureField("Passphrase", text: $passphrase)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .focused($focused, equals: .passphrase)
                    .onSubmit(submit)
                if creating {
                    SecureField("Repeat passphrase", text: $confirmation)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .focused($focused, equals: .confirm)
                        .onSubmit(submit)
                }
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button(creating ? "Create Vault" : "Unlock", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(busy || !ready)

            if creating {
                Text("There is no recovery. Lose this and the vault's contents are gone — "
                     + "faces and thumbnails rebuild themselves, your films and their "
                     + "metadata are untouched on the library.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            } else if Vault.exists {
                // The way out of a forgotten passphrase, stated rather than
                // hidden: nothing irreplaceable is in there, so starting over
                // is a real option and not a disaster.
                Text("Forgotten it? The vault holds only what this Mac can rebuild. "
                     + "Delete \(Vault.imageURL.lastPathComponent) and make a new one.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(40)
        // The width FLOOR is load-bearing: without it, SwiftUI probes this
        // view's minimum height at near-zero width, and the fixedSize(vertical:
        // true) blurbs wrap one character per line — a ~4350pt minimum that
        // inflated the whole window on a fresh launch (measured as a 900x4353
        // window on an 848pt screen-sharing display, the passphrase field
        // centred thousands of points below the glass). LockScreenView already
        // declares its floor; this gate just never had.
        .frame(minWidth: 480, minHeight: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = .passphrase }
    }

    private var blurb: String {
        creating
            ? "Everything this app learns about your collection — faces, chapter frames, "
            + "scene stills, logs, the library index and your saved keys — lives in one "
            + "encrypted file. Without it open there is nothing to show."
            : "Your library index, thumbnails and saved keys are inside it."
    }

    private var ready: Bool {
        creating
            ? passphrase.count >= Self.minimumLength && passphrase == confirmation
            : !passphrase.isEmpty
    }

    private func submit() {
        guard ready, !busy else { return }
        busy = true
        error = nil
        let secret = passphrase
        let makingOne = creating
        Task.detached {
            do {
                if makingOne {
                    try Vault.create(passphrase: secret)
                } else {
                    try Vault.mount(passphrase: secret)
                }
                await MainActor.run {
                    passphrase = ""; confirmation = ""; busy = false
                    // The two credentials come out of the plist the moment
                    // there is somewhere better. Tiny, unambiguous, and
                    // leaving them behind is the bug — so no button for these,
                    // unlike the file stores, which move gigabytes and get a
                    // preview first.
                    VaultSecrets.adoptFromDefaults("stashAPIKey")
                    VaultSecrets.adoptFromDefaults("remoteAccessToken")
                    onOpen()
                }
            } catch {
                await MainActor.run {
                    busy = false
                    // hdiutil says "Authentication error" for a wrong
                    // passphrase, which reads like a bug rather than a typo.
                    let detail = error.localizedDescription
                    self.error = detail.localizedCaseInsensitiveContains("authentication")
                        ? "That passphrase didn't open it."
                        : detail
                }
            }
        }
    }
}

/// A disc while it works, a padlock while it waits. Mounting a sparsebundle
/// takes a moment and the button going grey is not enough to say why.
private struct SpinningDiscOrLock: View {
    let busy: Bool

    var body: some View {
        if busy {
            SpinningDisc(size: 44)
        } else {
            Image(systemName: "lock.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
        }
    }
}
