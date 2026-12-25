import Foundation

/// What a web sign-in keeps while its browser is open: the one-time secret
/// (the PKCE verifier) and the state (MR-1041).
///
/// `SSOService` saves both before the browser opens and removes them when the
/// sign-in ends. If the app is killed in between, they stay in the app's
/// settings. Nothing can use them any more: the browser's answer goes to the
/// process that opened it. So the app removes them at its start, when no
/// sign-in can be open yet.
///
/// Foundation-only, pinned by PendingSignInTests; SSOService and AuthViewModel
/// cannot be compiled into that bundle.
enum PendingSignIn {
    private static let verifierKey = "sso_code_verifier"
    private static let stateKey = "sso_state"
    private static let savedAtKey = "sso_saved_at"

    /// Many times the ~60 s in which the browser's code is good. Mirrors
    /// Android's OAuthStateStore.MAX_AGE_MS.
    static let maxAge: TimeInterval = 10 * 60

    static func save(verifier: String, state: String,
                     in defaults: UserDefaults = .standard, now: Date = Date()) {
        defaults.set(verifier, forKey: verifierKey)
        defaults.set(state, forKey: stateKey)
        defaults.set(now.timeIntervalSince1970, forKey: savedAtKey)
    }

    /// Nil when nothing is saved, or when it is older than `maxAge`.
    static func saved(in defaults: UserDefaults = .standard,
                      now: Date = Date()) -> (verifier: String, state: String)? {
        let age = now.timeIntervalSince1970 - defaults.double(forKey: savedAtKey)
        guard let verifier = defaults.string(forKey: verifierKey),
              let state = defaults.string(forKey: stateKey),
              age >= 0, age <= maxAge else { return nil }
        return (verifier, state)
    }

    static func clear(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: verifierKey)
        defaults.removeObject(forKey: stateKey)
        defaults.removeObject(forKey: savedAtKey)
    }
}
