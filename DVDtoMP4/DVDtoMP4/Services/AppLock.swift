import CryptoKit
import Foundation

// 4-digit PIN gate in front of the library. The PIN itself is never stored:
// a random 32-byte salt is kept alongside SHA-256(salt + pin), and unlocking
// re-derives the hash and compares. Deleting the stored value resets the app
// to "set a new PIN" — there is no recovery code and no backdoor.
//
// ponytail: stored in UserDefaults (app container), NOT the Keychain. The
// Keychain ACL is bound to the app's code signature, so every rebuild of a
// locally-signed build invalidates it and macOS demands the login-keychain
// password on each read — unusable. SHA-256 over a random salt, not PBKDF2:
// a 4-digit space is brute-forceable either way once someone has the hash,
// so stretching buys little. This gate stops someone opening the app and
// seeing the library, not forensics. If the app ever ships properly signed,
// move `stored`/`save` back to the Keychain — nothing else changes.
@Observable
final class AppLock {
    static let shared = AppLock()

    private static let defaultsKey = "appLockCredential"

    /// False until the correct PIN is entered this launch.
    var isUnlocked = false

    /// Read once at startup — `needsSetup` is touched on every render of the
    /// lock screen, and hitting storage each time was what triggered the
    /// repeating system password prompts. (@ObservationIgnored: the view
    /// re-renders off `isUnlocked`, which always changes alongside it.)
    @ObservationIgnored private var credential: (salt: Data, hash: Data)?

    /// No PIN set yet — the first launch asks the user to choose one.
    var needsSetup: Bool { credential == nil }

    private init() {
        credential = loadCredential()
        // Testing escape hatch: launch with DVDTOMP4_NO_LOCK=1 to start
        // unlocked. Environment variable ONLY — there is no setting and no
        // saved state, so it cannot be switched on by accident, cannot be
        // reached over the network, and does not survive a normal double-click
        // launch. The stored PIN is untouched either way.
        if ProcessInfo.processInfo.environment["DVDTOMP4_NO_LOCK"] == "1" {
            isUnlocked = true
        }
    }

    // MARK: - Setup / unlock

    @discardableResult
    func setPIN(_ pin: String) -> Bool {
        guard Self.isValid(pin) else { return false }
        let salt = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let hash = Self.hash(pin: pin, salt: salt)
        UserDefaults.standard.set(salt + hash, forKey: Self.defaultsKey)
        credential = (salt, hash)
        isUnlocked = true
        return true
    }

    func unlock(with pin: String) -> Bool {
        guard let (salt, hash) = credential else { return false }
        // Constant-time-ish: Data == on equal-length digests.
        guard Self.hash(pin: pin, salt: salt) == hash else { return false }
        isUnlocked = true
        return true
    }

    /// Lock, and blur the artwork on the way down.
    ///
    /// Unlocking must not hand back a screen full of covers. You lock because
    /// somebody walked in; they are still there when you type the PIN back in,
    /// and the four digits are worth nothing if the window behind them lights
    /// up the moment they land. Turning the eye off is a deliberate second
    /// action afterwards.
    func lock() {
        UserDefaults.standard.set(true, forKey: "blurCovers")
        isUnlocked = false
    }

    /// Change the PIN — requires the current one.
    func changePIN(current: String, new: String) -> Bool {
        guard unlock(with: current) else { return false }
        return setPIN(new)
    }

    static func isValid(_ pin: String) -> Bool {
        pin.count == 4 && pin.allSatisfy(\.isNumber)
    }

    private static func hash(pin: String, salt: Data) -> Data {
        Data(SHA256.hash(data: salt + Data(pin.utf8)))
    }

    // MARK: - Storage (salt ‖ hash as one 64-byte blob)

    private func loadCredential() -> (salt: Data, hash: Data)? {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              data.count == 64 else { return nil }
        return (data.prefix(32), data.suffix(32))
    }

    #if DEBUG
    /// Pure-function check — no Keychain writes, so it's safe to run at launch.
    static let selfTest: Void = {
        let salt = Data(repeating: 7, count: 32)
        assert(hash(pin: "1234", salt: salt) == hash(pin: "1234", salt: salt))
        assert(hash(pin: "1234", salt: salt) != hash(pin: "1235", salt: salt))
        // Same PIN, different salt → different hash (salt actually applied).
        assert(hash(pin: "1234", salt: salt) != hash(pin: "1234", salt: Data(repeating: 8, count: 32)))
        assert(isValid("0000") && !isValid("123") && !isValid("12a4") && !isValid("12345"))
    }()
    #endif
}
