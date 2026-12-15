import Foundation

// MR-1949: the app's credential-bearing models print only what a log may show.
// The mechanism (`Redaction`, `CredentialRedacting`) is CredentialRedaction.swift,
// which the PacketTunnel extension compiles too; these conformances name app
// models, so they live here, in the app and BirdoVPNTests only (MR-2044).

// MARK: - Session

extension TokenPairData: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("accessToken", Redaction.marker), ("refreshToken", Redaction.marker)]
    }
}

extension LoginResult: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        switch self {
        case .success(let tokens):
            return [("success", tokens.description)]
        case .twoFactorRequired:
            return [("twoFactorRequired", "challengeToken: \(Redaction.marker)")]
        }
    }
}

extension AnonymousRegistration: CredentialRedacting {
    /// `anonymousId` is the account's only credential.
    var redactedFields: [(label: String, value: String)] {
        [("anonymousId", Redaction.optional(anonymousId)), ("tokens", tokens.description)]
    }
}

extension UserProfile: CredentialRedacting {
    /// Leaves out `email`, `name` and `accountNumber`, like Android's
    /// UserProfile: the email of an older backend's anonymous account carries
    /// its account number.
    var redactedFields: [(label: String, value: String)] {
        [
            ("id", id),
            ("accountType", Redaction.plain(accountType)),
            ("isAnonymous", Redaction.plain(isAnonymousField)),
            ("hasPassword", "\(hasPassword)"),
            ("isSSO", "\(isSSO)"),
        ]
    }
}

// MARK: - Sign-up proof-of-work (MR-2152)

extension PowChallengeResponse: CredentialRedacting {
    /// With a nonce the challenge is the proof a sign-up spends: never printed.
    var redactedFields: [(label: String, value: String)] {
        [
            ("op", Redaction.plain(op)),
            ("difficulty", Redaction.plain(difficulty)),
            ("challenge", Redaction.optional(challenge)),
        ]
    }
}

extension SignupPowRefusal: CredentialRedacting {
    /// The server's refusal code and status: no secret, but its field is
    /// named `code`, which the credential scan cannot tell from one.
    var redactedFields: [(label: String, value: String)] {
        [("status", "\(status)"), ("code", code)]
    }
}

extension PowSolution: CredentialRedacting {
    /// A solved challenge is spendable once.
    var redactedFields: [(label: String, value: String)] {
        [("challenge", Redaction.marker), ("nonce", Redaction.marker)]
    }
}

// MARK: - Sign-in request bodies

extension LoginBody: CredentialRedacting {
    /// Leaves out the email, the password and the device identifiers.
    var redactedFields: [(label: String, value: String)] {
        [("platform", platform), ("platformVersion", platformVersion), ("appVersion", appVersion)]
    }
}

extension AnonymousLoginBody: CredentialRedacting {
    /// Leaves out the account number, the password and the device identifiers.
    var redactedFields: [(label: String, value: String)] {
        [("platform", platform), ("platformVersion", platformVersion), ("appVersion", appVersion)]
    }
}

extension TwoFactorBody: CredentialRedacting {
    /// Neither the challenge nor the TOTP / backup code in `token`.
    var redactedFields: [(label: String, value: String)] {
        [("challengeToken", Redaction.marker), ("token", Redaction.marker)]
    }
}

extension AppleNativeBody: CredentialRedacting {
    /// Neither Apple's identity token nor the nonce it was bound to.
    var redactedFields: [(label: String, value: String)] {
        [
            ("identityToken", Redaction.marker),
            ("nonce", Redaction.marker),
            ("platform", platform),
            ("platformVersion", platformVersion),
            ("appVersion", appVersion),
        ]
    }
}

extension SsoExchangeBody: CredentialRedacting {
    /// Leaves out `code` and `codeVerifier` (together they redeem the handoff
    /// for a token pair) and the device identifiers.
    var redactedFields: [(label: String, value: String)] {
        [("platform", platform), ("platformVersion", platformVersion), ("appVersion", appVersion)]
    }
}

extension RefreshBody: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("refresh_token", Redaction.marker)]
    }
}

/// MR-2532: the tokens a sign-out ends on the server (RefreshAnswer.swift).
extension SignOutTokens: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("accessToken", Redaction.optional(accessToken)), ("refreshToken", Redaction.optional(refreshToken))]
    }
}

/// MR-2613 (D-3): the sign-out's peer release (RefreshAnswer.swift). The key
/// id prints as in `VPNConnectionConfig`; the bearer never does.
extension SignOutRelease: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("keyId", Redaction.plain(keyId)), ("bearer", Redaction.optional(bearer))]
    }
}

// MARK: - Sign-in responses

extension TokenPairDTO: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("accessToken", Redaction.marker), ("refreshToken", Redaction.marker)]
    }
}

extension AuthTokensResponse: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [
            ("ok", Redaction.plain(ok)),
            ("tokens", tokens?.description ?? "nil"),
            ("requiresTwoFactor", Redaction.plain(requiresTwoFactor)),
            ("challengeToken", Redaction.optional(challengeToken)),
            ("anonymousId", Redaction.optional(anonymousId)),
        ]
    }
}

extension RefreshTokensResponse: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("accessToken", Redaction.marker), ("refreshToken", Redaction.optional(refreshToken))]
    }
}

// MARK: - Account deletion

extension DeleteAccountBody: CredentialRedacting {
    /// Which of them was sent still shows; none of their values do.
    var redactedFields: [(label: String, value: String)] {
        [
            ("password", Redaction.optional(password)),
            ("twoFactorCode", Redaction.optional(twoFactorCode)),
            ("appleAuthorizationCode", Redaction.optional(appleAuthorizationCode)),
            ("accountNumber", Redaction.optional(accountNumber)),
            ("emailCode", Redaction.optional(emailCode)),
            ("appleIdentityToken", Redaction.optional(appleIdentityToken)),
            ("appleNonce", Redaction.optional(appleNonce)),
            // MR-179 hold fallback: the method is not a secret.
            ("stepUpMethod", Redaction.plain(stepUpMethod)),
        ]
    }
}

extension DeletionAppleProof: CredentialRedacting {
    /// MR-179: the Apple re-sign-in proof for a deletion. Never printed.
    var redactedFields: [(label: String, value: String)] {
        [
            ("authorizationCode", Redaction.optional(authorizationCode)),
            ("identityToken", Redaction.optional(identityToken)),
            ("nonce", Redaction.optional(nonce)),
        ]
    }
}

extension DeletionAppleNonce: CredentialRedacting {
    /// MR-2627 (birdo-web #987): the single-use nonce the server issued for a
    /// deletion. Never printed; its lifetime is not a secret.
    var redactedFields: [(label: String, value: String)] {
        [
            ("nonce", Redaction.marker),
            ("expiresInSeconds", Redaction.plain(expiresInSeconds)),
        ]
    }
}

extension DeletionAppleCredential: CredentialRedacting {
    /// MR-2627: what Apple's sheet answered for a deletion. Never printed.
    var redactedFields: [(label: String, value: String)] {
        [
            ("authorizationCode", Redaction.marker),
            ("identityToken", Redaction.optional(identityToken)),
        ]
    }
}

extension DeletionAppleFlow.Outcome: CredentialRedacting {
    /// MR-2627: the Apple step's outcome; a proof prints redacted.
    var redactedFields: [(label: String, value: String)] {
        switch self {
        case .proof(let proof): return [("proof", proof.description)]
        case .cancelled: return [("cancelled", "true")]
        case .appleFailed: return [("appleFailed", "true")]
        }
    }
}

extension DeletionAppleState: CredentialRedacting {
    /// MR-2627: the deletion dialog's Apple step; a proof waiting to be sent
    /// prints as a marker.
    var redactedFields: [(label: String, value: String)] {
        let required: (label: String, value: String) =
            ("identityTokenRequired", Redaction.plain(identityTokenRequired))
        switch step {
        case .notRun: return [("step", "notRun"), required]
        case .ready: return [("step", "ready(\(Redaction.marker))"), required]
        case .declined: return [("step", "declined"), required]
        }
    }
}

// MARK: - App Store purchases

extension ApplePurchaseTokenResponse: CredentialRedacting {
    /// The token that binds an App Store purchase to this account.
    var redactedFields: [(label: String, value: String)] {
        [("appAccountToken", Redaction.marker)]
    }
}

extension AppleLinkBody: CredentialRedacting {
    /// Apple's signed transaction, like Android's Play purchase token.
    var redactedFields: [(label: String, value: String)] {
        [("signedTransaction", Redaction.marker)]
    }
}

// MARK: - Connect

extension VPNConnectionConfig: CredentialRedacting {
    /// Never the tunnel's private key or pre-shared key, nor the BirdoPQ
    /// ciphertext in `rosenpassPublicKey` the PSK is derived from (Android
    /// ConnectResponse redacts the same three).
    var redactedFields: [(label: String, value: String)] {
        [
            ("serverAddress", serverAddress),
            ("serverPort", "\(serverPort)"),
            ("privateKey", Redaction.marker),
            ("publicKey", publicKey),
            ("presharedKey", Redaction.optional(presharedKey)),
            ("addresses", "\(addresses)"),
            ("dns", "\(dns)"),
            ("allowedIPs", "\(allowedIPs)"),
            ("mtu", Redaction.plain(mtu)),
            ("keyId", Redaction.plain(keyId)),
            ("deferredKeyId", Redaction.plain(deferredKeyId)),
            ("quantumEnabled", Redaction.plain(quantumEnabled)),
            ("rosenpassPublicKey", Redaction.optional(rosenpassPublicKey)),
            ("rosenpassEndpoint", Redaction.plain(rosenpassEndpoint)),
            // MR-2597: public by design, still never printed.
            ("pqKeyConfirmTag", pqKeyConfirmTag.description),
            ("clientUpdate", Redaction.plain(clientUpdate)),
            ("multiHop", Redaction.plain(multiHop)),
        ]
    }
}

// MARK: - Live rebuild

extension TunnelProfileSnapshot: CredentialRedacting {
    /// Never the private or pre-shared key. The provider configuration shows
    /// only its keys: a profile written by an older build may still carry the
    /// heartbeat token itself (see `VPNManager.restoreProfile`).
    var redactedFields: [(label: String, value: String)] {
        [
            ("providerConfiguration", "\(providerConfiguration.keys.sorted())"),
            ("serverAddress", serverAddress),
            ("privateKey", Redaction.marker),
            ("presharedKey", Redaction.optional(presharedKey)),
        ]
    }
}

// MARK: - Account identity

extension AccountIdentity.Resolved: CredentialRedacting {
    /// The account number is the anonymous account's only credential.
    var redactedFields: [(label: String, value: String)] {
        [("isAnonymous", "\(isAnonymous)"), ("accountNumber", Redaction.optional(accountNumber))]
    }
}

// MARK: - Anonymous number replacement (MR-1707)

extension RotatePrepareBody: CredentialRedacting {
    /// The current number, the password and the 2FA code are all proofs.
    var redactedFields: [(label: String, value: String)] {
        [
            ("currentNumber", Redaction.marker),
            ("password", Redaction.optional(password)),
            ("twoFactorCode", Redaction.optional(twoFactorCode)),
        ]
    }
}

extension RotatePrepareResponse: CredentialRedacting {
    /// The NEW number is the account's only credential.
    var redactedFields: [(label: String, value: String)] {
        [("newNumber", Redaction.marker), ("expiresInSeconds", Redaction.plain(expiresInSeconds))]
    }
}

extension RotateConfirmBody: CredentialRedacting {
    /// Leaves out the device identifiers, like every sign-in body.
    var redactedFields: [(label: String, value: String)] {
        [("newNumber", Redaction.marker), ("platform", platform), ("appVersion", appVersion)]
    }
}

extension RotateConfirmResponse: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("ok", Redaction.plain(ok)), ("tokens", Redaction.optional(tokens?.accessToken))]
    }
}

extension RotationFlow: CredentialRedacting {
    /// `newNumber` is held in memory between the steps and never printed.
    var redactedFields: [(label: String, value: String)] {
        [
            ("step", "\(step)"),
            ("newNumber", Redaction.optional(newNumber)),
            ("saved", "\(saved)"),
            ("notice", Redaction.plain(notice)),
        ]
    }
}

// MARK: - Post-quantum (MR-2287)

extension PQDecapsulationPlan: CredentialRedacting {
    /// The server's per-connect nonce is the HKDF info of this session's PSK:
    /// printed as present, never as bytes. The ciphertext prints as its length.
    var redactedFields: [(label: String, value: String)] {
        switch self {
        case .classical:
            return [("plan", "classical")]
        case .derive(let ciphertext, _, let confirmTag):
            // MR-2597: the key-confirmation tag, present or absent, never as bytes.
            return [("plan", "derive"), ("ciphertext", "\(ciphertext.count) bytes"), ("nonce", Redaction.marker),
                    ("confirmTag", confirmTag == nil ? "absent" : Redaction.marker)]
        }
    }
}
