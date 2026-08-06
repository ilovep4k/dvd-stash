import SwiftUI

// The gate in front of everything. Shown until the PIN is entered — on first
// launch it asks the user to choose one (twice, to catch a typo). No library
// data is drawn behind it: ContentView isn't constructed until unlocked.
struct LockScreenView: View {
    @Environment(AppLock.self) private var lock

    @State private var pin = ""
    @State private var confirmPIN = ""
    @State private var error: String?
    @FocusState private var focused: Field?

    private enum Field { case pin, confirm }

    private var isSetup: Bool { lock.needsSetup }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(isSetup ? "Choose a 4-digit PIN" : "Enter your PIN")
                .font(.title2.bold())
            Text(isSetup
                 ? "It protects this library on this Mac. There's no recovery — pick something you'll remember."
                 : "This library is locked.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            VStack(spacing: 8) {
                SecureField("PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.monospacedDigit())
                    .multilineTextAlignment(.center)
                    .frame(width: 140)
                    .focused($focused, equals: .pin)
                    .onSubmit(submit)
                    .onChange(of: pin) { _, value in pin = Self.clean(value) }
                if isSetup {
                    SecureField("Confirm", text: $confirmPIN)
                        .textFieldStyle(.roundedBorder)
                        .font(.title3.monospacedDigit())
                        .multilineTextAlignment(.center)
                        .frame(width: 140)
                        .focused($focused, equals: .confirm)
                        .onSubmit(submit)
                        .onChange(of: confirmPIN) { _, value in confirmPIN = Self.clean(value) }
                }
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button(isSetup ? "Set PIN" : "Unlock", action: submit)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!AppLock.isValid(pin) || (isSetup && !AppLock.isValid(confirmPIN)))
        }
        .padding(40)
        .frame(minWidth: 460, minHeight: 420)
        .onAppear { focused = .pin }
    }

    /// Digits only, 4 max — typing is the only input, so filter at the source.
    private static func clean(_ value: String) -> String {
        String(value.filter(\.isNumber).prefix(4))
    }

    private func submit() {
        error = nil
        if isSetup {
            guard pin == confirmPIN else {
                error = "Those don't match."
                confirmPIN = ""
                focused = .confirm
                return
            }
            guard lock.setPIN(pin) else {
                error = "Couldn't save the PIN to the Keychain."
                return
            }
        } else {
            guard lock.unlock(with: pin) else {
                error = "Wrong PIN."
                pin = ""
                focused = .pin
                return
            }
        }
        pin = ""
        confirmPIN = ""
    }
}
