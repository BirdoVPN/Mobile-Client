import CryptoKit
import Foundation

// What happens to the VPN and to the account number when a sign-in is over.
//
// The VPN stays on and keeps its keys until it is off. The account number
// stays when the sign-in ran out by itself.
//
// Foundation and CryptoKit only, compiled into the app and BirdoVPNTests
// (project.yml). AuthViewModel, VpnViewModel and VPNManager ask;
// SessionExpiryTests runs it.

/// What a start of the app finds of the last sign-in.
enum StoredSignIn: Equatable, Sendable {
    case nothing
    /// One of the two tokens is still good.
    case live
    /// The day of the refresh token is over.
    case ranOut
    /// Over for another reason: the refresh token is spent, or the tokens name
    /// no day.
    case ended
    /// The keychain does not say what it holds. Nothing is changed then, and
    /// the next start asks again.
    case unreadable

    static func of(access: KeychainLookup, refresh: KeychainLookup,
                   refreshIsSpent: Bool, now: Date) -> StoredSignIn {
        for lookup in [access, refresh] {
            if case .failed = lookup { return .unreadable }
        }
        if refreshIsSpent { return .ended }
        if access == .notFound, refresh == .notFound { return .nothing }
        let days = [access, refresh].map { lookup in
            lookup.data.flatMap { String(data: $0, encoding: .utf8) }.flatMap(TokenClaims.expiry(of:))
        }
        if days.contains(where: { $0.map { $0 > now } ?? false }) { return .live }
        return days[1] == nil ? .ended : .ranOut
    }
}

/// What a token says about itself. Only read, never believed: what it is good
/// for is the server's to say.
enum TokenClaims {
    /// The account it was given to.
    static func account(of token: String) -> String? {
        claims(of: token)?["sub"] as? String
    }

    static func expiry(of token: String) -> Date? {
        (claims(of: token)?["exp"] as? TimeInterval).map(Date.init(timeIntervalSince1970:))
    }

    private static func claims(of token: String) -> [String: Any]? {
        let segments = token.split(separator: ".")
        guard segments.count >= 2 else { return nil }
        var payload = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

/// A VPN that runs on after its sign-in is over.
enum LeftVPN {
    // MARK: Whose it is

    /// There while such a VPN may be on: which account it belongs to, as a
    /// digest.
    static let ownerKey = "left_vpn_owner_v1"

    /// - Parameter tokens: the tokens of the sign-in that is over. Either
    ///   names the account.
    static func keep(ownerOf tokens: [String?], in defaults: UserDefaults) {
        let account = tokens.compactMap { $0 }.compactMap(TokenClaims.account(of:)).first
        defaults.set(account.map(digest) ?? "", forKey: ownerKey)
    }

    static func isKept(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: ownerKey) != nil
    }

    static func forget(in defaults: UserDefaults) {
        defaults.removeObject(forKey: ownerKey)
    }

    /// Whether it may stay on for a new sign-in: only when it is known to
    /// belong to the same account. Asked once per sign-in; the owner is
    /// forgotten with it.
    static func staysOn(for accessToken: String, in defaults: UserDefaults) -> Bool {
        defer { forget(in: defaults) }
        guard let owner = defaults.string(forKey: ownerKey),
              let account = TokenClaims.account(of: accessToken) else { return false }
        return digest(account) == owner
    }

    private static func digest(_ account: String) -> String {
        SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: What the app says

    /// What is known of it right now.
    enum State: Equatable, Sendable {
        /// The tunnel has just answered.
        case answers
        /// It has not, and it is still up.
        case silent
        /// It is off, and nobody tapped Disconnect.
        case off
    }

    static let endsSoon = "Your session has expired. The VPN ends soon. Sign in again to keep it."
    static let isOff = "Your session has expired and the VPN is off. Your traffic isn't protected. Sign in again."
    static let wasAnotherAccounts = "Your VPN belonged to the account that was signed in before. "
        + "It is off now, and your traffic isn't protected. Tap Connect."

    /// - Parameter isProtected: Home says "Protected" above these words.
    static func words(_ state: State?, isProtected: Bool) -> String? {
        switch state {
        case .answers: return isProtected ? endsSoon : nil
        case .off: return isOff
        case .silent, nil: return nil
        }
    }
}

/// The rule that dials the VPN again is on, and the key it needs is gone.
enum LostVPNKey {
    struct Look: Equatable, Sendable {
        /// A tunnel runs, or the app itself is dialling one.
        var isBusy: Bool
        /// iOS dials the VPN again by itself.
        var redials: Bool
        /// Whether the keys the VPN needs are stored. nil: the keychain does
        /// not say, as on a device nobody has unlocked yet.
        var hasKeys: Bool?

        var isLost: Bool { redials && !isBusy && hasKeys == false }
    }

    /// - Parameter lookups: one for every key the VPN's profile names.
    static func hasKeys(_ lookups: [KeychainLookup]) -> Bool? {
        var isKnown = true
        for lookup in lookups {
            switch lookup {
            case .found(let key) where !key.isEmpty: continue
            case .found, .notFound: return false
            case .failed: isKnown = false
            }
        }
        return isKnown ? true : nil
    }

    /// The time between the two looks.
    static let pause: Duration = .seconds(2)

    /// Two looks have to agree before anything is ended.
    @MainActor
    static func isLost(look: @MainActor () -> Look, pause: @MainActor () async -> Void) async -> Bool {
        guard look().isLost else { return false }
        await pause()
        return look().isLost
    }

    static let ended = "The VPN could not start again. It is off now, and your traffic isn't protected. Tap Connect."
}
