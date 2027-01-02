import Foundation
import CommonCrypto
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

/// On-device WireGuard (Curve25519) keypair as WireGuard-format Base64 strings.
///
/// Generating the keypair locally keeps the tunnel PRIVATE key on the device:
/// we send only the public key, the backend registers it as this connection's
/// peer key and omits `privateKey` from the response. This is parity with
/// Android's FIX-1-1 (`BirdoRepository.connectVpn` → `com.wireguard.crypto.KeyPair`).
/// Previously iOS sent no client public key, so the operator's control plane
/// minted and transmitted every iOS user's WireGuard private key over the wire.
enum WireGuardKeypair {
    static func generate() -> (privateKey: String, publicKey: String) {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        return (
            priv.rawRepresentation.base64EncodedString(),
            priv.publicKey.rawRepresentation.base64EncodedString()
        )
    }
}

/// Client version reported in the User-Agent and every device payload. Read
/// from the bundle so a release bump propagates automatically — backend
/// telemetry keys off this value, and any future iOS version floor enforces
/// against it.
///
/// The fallback is deliberately NOT a plausible version. It used to be "1.0.0",
/// which was also the value both Info.plists hardcoded, so a genuine release and
/// a completely unversioned build were indistinguishable on the wire — and were,
/// for months. "0.0.0-unknown" can never be mistaken for a shipped version, so
/// if it ever appears in telemetry it names its own bug.
private let kBirdoClientVersion: String = {
    guard let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
          !v.isEmpty
    else { return "0.0.0-unknown" }
    return v
}()

/// HTTP client for the Birdo VPN API.
final class APIClient: @unchecked Sendable {
    static let shared = APIClient()

    private let baseURL: URL
    /// The Next.js WEB origin.
    ///
    /// `/api/client-config` is served by the web app, NOT by the NestJS backend
    /// behind `api.birdo.app` (Caddy maps that subdomain straight to the API
    /// with no `/api` prefix), so it cannot be built relative to `baseURL`.
    /// It rides the SAME pinned `session`: `PinningDelegate`'s set IS the
    /// `birdo.app` pin set, so this host is protected by the same verifier as
    /// every other request.
    private let webBaseURL: URL
    private let session: URLSession
    private let keychain: KeychainService
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    /// Single in-flight refresh task. Concurrent 401s await the same task
    /// instead of racing each other or retrying with the stale token. While
    /// the server's wait or a backoff runs (MR-1771, MR-2500), a refresh is
    /// not sent and fails with the status that started the wait. One that is
    /// sent has the time iOS lends it until its pair is stored.
    private let refreshActor = RefreshCoordinator(heldError: { APIError.httpError($0) },
                                                  lent: { try await SystemBackgroundTime.during($0) })

    /// Monotonic session generation. `invalidateSession()` (called by
    /// AuthViewModel.completeLocalLogout) bumps it; an in-flight refresh
    /// captures it before the network call and refuses to persist rotated
    /// tokens if it changed — fencing ALL post-logout writes so a refresh that
    /// lands AFTER sign-out can never resurrect the wiped session (finding #1).
    private let sessionGeneration = SessionGeneration()

    /// MR-2581: the refresh token the server last answered 401 to while it was
    /// the stored one, so a sign-out for that 401 spares a pair stored after it.
    private let deadRefreshToken = DeadRefreshToken()

    /// MR-3300: why the server ended the session that 401 answered, if it said.
    private let endedSessionReason = EndedSessionReason()

    /// Memoised device identity — see `deviceContext()`. Idempotent, so a
    /// concurrent double-COMPUTE simply recomputes the same value — but the
    /// read/write themselves cross concurrency domains, so they go through
    /// `deviceContextLock` (an unsynchronised var in an `@unchecked Sendable`
    /// class is a data race, and a hard error under Swift 6 strict checking).
    private let deviceContextLock = NSLock()
    /// A mint that has not yet reached the keychain. Keeps the id stable for
    /// this process while writes keep failing -- see `deviceContext()`.
    private var pendingDeviceId: String?
    private var _cachedDeviceContext: DeviceIdentity?
    private var cachedDeviceContext: DeviceIdentity? {
        get { deviceContextLock.lock(); defer { deviceContextLock.unlock() }; return _cachedDeviceContext }
        set { deviceContextLock.lock(); defer { deviceContextLock.unlock() }; _cachedDeviceContext = newValue }
    }

    init(
        baseURL: URL = URL(string: "https://api.birdo.app")!,
        webBaseURL: URL = URL(string: "https://birdo.app")!,
        keychain: KeychainService = .shared
    ) {
        self.baseURL = baseURL
        self.webBaseURL = webBaseURL
        self.keychain = keychain
        self.decoder = JSONDecoder()
        // One factory for the encoder so ConnectContractTests encodes the
        // connect bodies with EXACTLY this configuration (K5).
        self.encoder = ConnectWire.makeEncoder()

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        // Platform-specific since owner item 96: a Mac says macOS, not iOS
        // (ClientIdentity). The PacketTunnel heartbeat sends the same pair.
        config.httpAdditionalHeaders = [
            "User-Agent": ClientIdentity.userAgent(version: kBirdoClientVersion),
            "X-Desktop-Client": ClientIdentity.clientHeaderValue,
            // MR-197 / MR-1754: the contract version this build speaks.
            "X-Birdo-Contract": ClientIdentity.contractVersion,
        ]
        // SEC: Disable HTTP cookies + URL cache so auth headers and JSON
        // bodies aren't persisted to disk between launches.
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let delegate = PinningDelegate()
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - Client configuration

    /// Fetch the public client configuration from the WEB origin.
    ///
    /// Bypasses the `request(...)` helper deliberately: that builds every URL
    /// relative to `baseURL` and threads the 401-refresh machinery, neither of
    /// which applies here. This endpoint takes NO token — the payload is
    /// identical for every user — so it is safe before sign-in, and a 401 on it
    /// could not be fixed by refreshing anything. It reuses `session`, which is
    /// the part that matters: the pinning delegate, the timeouts and the
    /// no-cookie/no-cache configuration all still apply.
    ///
    /// Throws on any failure. The CALLER owns the fallback, and the fallback
    /// for the BirdoShield gate is "available" — see
    /// `BirdoShieldGate.row(preference:available:)`. Returning a synthesized
    /// `dnsFilteringAvailable: false` here would hide a working feature on
    /// every offline device.
    func fetchClientConfig() async throws -> ClientConfigResponse {
        let url = webBaseURL.appendingPathComponent("api/client-config")
        guard url.scheme?.lowercased() == "https" else { throw APIError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            throw Self.error(status: http.statusCode, body: data, structured: false)
        }
        return try decoder.decode(ClientConfigResponse.self, from: data)
    }

    // MARK: - Auth

    func login(email: String, password: String) async throws -> LoginResult {
        // AUDIT-M-DRIFT: `/auth/login` is the WEB route — it answers `{ ok: true }`
        // and sets httpOnly cookies, returning no tokens at all, so a native client
        // could never obtain credentials from it. `/auth/login/desktop` is the
        // JSON-token route for bundled clients (gated on X-Desktop-Client, which
        // this session sets globally). Mirrors Android `BirdoApi.login`.
        let device = await deviceContext()
        // A-M78 / MR-2139: sent once without a proof; only a 429 `pow_required`
        // for op `login` (a failed-sign-in spike) is answered, once, with one.
        let data = try await SignupPowFlow.login(
            fetch: { [self] in try await fetchPowChallenge(op: SignupPowFlow.loginOp) },
            solve: { challenge, bits, deadline in
                try await SignupPow.solve(challenge: challenge, bits: bits, deadline: deadline)
            },
            send: { [self] pow in
                let body = try encoder.encode(LoginBody(
                    email: email,
                    password: password,
                    deviceId: device.id,
                    deviceName: device.name,
                    platformVersion: device.osVersion,
                    appVersion: kBirdoClientVersion,
                    pow: pow
                ))
                return try await post(path: "/auth/login/desktop", body: body, authenticated: false,
                                      refusal: Self.loginPowRefusal)
            },
            progress: { checking in await SignupPowStatus.shared.set(checking) }
        )
        return try parseAuthResponse(data)
    }

    /// The backend identifies the pending login by the challenge token issued
    /// alongside `{ requiresTwoFactor: true }` — it never re-accepts
    /// email/password. The token lives in the ViewModel between the two calls
    /// (NOT the keychain) and SURVIVES a failed code: the backend consumes it
    /// only after a successful verify (two-factor.controller.ts, rate-limited
    /// 10/min), so retrying a mistyped code with the same token is expected.
    func verifyTwoFactor(challengeToken: String, code: String) async throws -> TokenPairData {
        let body = try encoder.encode(TwoFactorBody(challengeToken: challengeToken, token: code))
        let data = try await post(path: "/auth/2fa/verify", body: body, authenticated: false)
        let parsed = try decoder.decode(AuthTokensResponse.self, from: data)
        guard let tokens = parsed.tokens, !tokens.accessToken.isEmpty else {
            throw APIError.invalidResponse
        }
        return TokenPairData(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken)
    }

    /// Log in to an EXISTING anonymous account. `anonymousId` is the 24-digit
    /// account number; `password` is sent only when non-nil (the backend
    /// deliberately rejects a password supplied to a password-less account, so
    /// callers must pass nil — not "" — when the field was left blank).
    /// Anonymous accounts CAN have 2FA (set via the website), hence the
    /// `LoginResult` return.
    func loginAnonymous(anonymousId: String, password: String?) async throws -> LoginResult {
        let device = await deviceContext()
        // A-M78 / MR-2139: the same one-retry proof as `login`.
        let data = try await SignupPowFlow.login(
            fetch: { [self] in try await fetchPowChallenge(op: SignupPowFlow.loginOp) },
            solve: { challenge, bits, deadline in
                try await SignupPow.solve(challenge: challenge, bits: bits, deadline: deadline)
            },
            send: { [self] pow in
                let body = try encoder.encode(AnonymousLoginBody(
                    anonymousId: anonymousId,
                    password: password,
                    deviceId: device.id,
                    deviceName: device.name,
                    platformVersion: device.osVersion,
                    appVersion: kBirdoClientVersion,
                    pow: pow
                ))
                return try await post(path: "/auth/login/anonymous", body: body, authenticated: false,
                                      refusal: Self.loginPowRefusal)
            },
            progress: { checking in await SignupPowStatus.shared.set(checking) }
        )
        return try parseAuthResponse(data)
    }

    /// Create a NEW anonymous account — `POST /auth/register/anonymous`
    /// (answers HTTP 201; body is device context only, the server mints the
    /// 24-digit ID). The returned `anonymousId` is surfaced ONCE and is the
    /// account's sole recovery credential — callers MUST persist/display it.
    /// Server rate limit: 3 creations per IP per hour.
    func registerAnonymous() async throws -> AnonymousRegistration {
        let device = await deviceContext()
        // MR-2152: the server issues and checks a sign-up proof-of-work; a
        // sign-up that sends none is judged by its stricter fallback tier. The
        // policy (one fresh challenge after a refusal, then one request
        // without a proof) is SignupPowFlow's.
        let data: Data
        do {
            data = try await SignupPowFlow.register(
                fetch: { [self] in try await fetchPowChallenge(op: SignupPowFlow.signupOp) },
                solve: { challenge, bits, deadline in
                    try await SignupPow.solve(challenge: challenge, bits: bits, deadline: deadline)
                },
                send: { [self] pow in
                    let body = try encoder.encode(DeviceInfoBody(
                        deviceId: device.id,
                        deviceName: device.name,
                        platformVersion: device.osVersion,
                        appVersion: kBirdoClientVersion,
                        pow: pow
                    ))
                    return try await post(path: "/auth/register/anonymous", body: body, authenticated: false,
                                          refusal: { status, data in
                        if let powRefusal = SignupPowRefusal.classify(status: status, body: data) { return powRefusal }
                        // MR-2220: a sign-up refused for the caller's country keeps its sentence.
                        return RegistrationRefusedError.classify(status: status, body: data)
                    })
                },
                progress: { checking in await SignupPowStatus.shared.set(checking) }
            )
        } catch let refusal as SignupPowRefusal {
            // The retries ran out: the server's own sentence, as any other refusal.
            throw APIError.serverMessage(
                refusal.message ?? "Could not create an anonymous account. Please try again.",
                status: refusal.status)
        }
        let parsed = try decoder.decode(AuthTokensResponse.self, from: data)
        guard parsed.ok != false, let tokens = parsed.tokens, !tokens.accessToken.isEmpty else {
            // Client-minted: the response WAS 2xx, we just could not use it.
            throw APIError.serverMessage("Could not create an anonymous account. Please try again.", status: nil)
        }
        return AnonymousRegistration(
            anonymousId: parsed.anonymousId,
            tokens: TokenPairData(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken)
        )
    }

    /// The `refusal:` hook of a sign-in request: a 429 `pow_required` for op
    /// `login` becomes `LoginPowRefusal` (carrying the error the request would
    /// have thrown), which `SignupPowFlow.login` answers once. Anything else is
    /// nil and takes the ordinary mapping.
    private static func loginPowRefusal(status: Int, data: Data) -> Error? {
        // MR-2210: an unverified e-mail keeps its own sentence.
        if let unverified = EmailNotVerifiedError.classify(status: status, body: data) { return unverified }
        guard LoginPowRefusal.matches(status: status, body: data) else { return nil }
        return LoginPowRefusal(original: Self.error(status: status, body: data))
    }

    /// A proof-of-work challenge for this network: `POST /auth/pow/challenge
    /// {"op":"signup"}` or `{"op":"login"}` (public; the path is this fixed
    /// constant, never one a response names). ANY failure (429, 503, offline,
    /// an unreadable answer) is nil: the sign-up then goes out without a proof
    /// and the server decides, and a sign-in keeps the refusal it had. Only
    /// cancellation propagates.
    private func fetchPowChallenge(op: String) async throws -> PowChallengeResponse? {
        do {
            let body = try encoder.encode(PowChallengeRequest(op: op))
            let data = try await post(path: "/auth/pow/challenge", body: body, authenticated: false)
            return try decoder.decode(PowChallengeResponse.self, from: data)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// SSO handoff exchange — `POST /auth/native/exchange`. The `code` is the
    /// single-use, ~60s-lived, PKCE-bound token the broker redirected back
    /// with (`birdo://auth?code=…`); fire this EXACTLY once per code (a replay
    /// gets 401 "This sign-in code has already been used"). Response shape is
    /// identical to password login — SSO does NOT bypass a user's 2FA.
    func exchangeSsoCode(code: String, codeVerifier: String) async throws -> LoginResult {
        let device = await deviceContext()
        let body = try encoder.encode(SsoExchangeBody(
            code: code,
            codeVerifier: codeVerifier,
            deviceId: device.id,
            deviceName: device.name,
            platformVersion: device.osVersion,
            appVersion: kBirdoClientVersion
        ))
        let data = try await post(path: "/auth/native/exchange", body: body, authenticated: false)
        return try parseAuthResponse(data)
    }

    /// Sign in with Apple — `POST /auth/apple/native`.
    ///
    /// Apple's native flow is NOT a PKCE round trip: `ASAuthorizationController`
    /// hands the app a signed identity token, so there is no code to exchange
    /// and no client secret. The backend verifies RS256 + `iss` + `aud` + `exp`
    /// and that the token was minted for this bundle id.
    ///
    /// `nonce` is the RAW per-attempt value; Apple received its SHA-256. The
    /// server hashes what we send and compares against the token's `nonce`
    /// claim, so sending the hash here would compare a hash of a hash and the
    /// replay protection would be silently dead while sign-in still worked.
    ///
    /// Response shape is identical to password and SSO login — Apple sign-in
    /// does NOT bypass a user's 2FA.
    func loginWithApple(identityToken: String, nonce: String) async throws -> LoginResult {
        let device = await deviceContext()
        let body = try encoder.encode(AppleNativeBody(
            identityToken: identityToken,
            nonce: nonce,
            deviceId: device.id,
            deviceName: device.name,
            platformVersion: device.osVersion,
            appVersion: kBirdoClientVersion
        ))
        let data = try await post(path: "/auth/apple/native", body: body, authenticated: false,
                                  refusal: { status, data in RegistrationRefusedError.classify(status: status, body: data) })
        return try parseAuthResponse(data)
    }

    /// Identity hydration — `GET /auth/me` (Bearer). Login is never blocked on
    /// this call; a failure leaves the session logged-in with `user == nil`.
    /// Moved off the brute-force rate bucket server-side (web #279), but do
    /// not poll it.
    func fetchProfile() async throws -> UserProfile {
        let data = try await get(path: "/auth/me")
        return try decoder.decode(UserProfile.self, from: data)
    }

    /// Best-effort server-side session revocation — `POST /auth/logout`.
    /// Never throws: local sign-out proceeds regardless. Takes the tokens
    /// explicitly because the caller clears the keychain synchronously right
    /// after firing this (the stored ones would already be gone).
    ///
    /// MR-2532: it NEVER refreshes (`SignOutRevocation`). The bearer goes only
    /// while the access token is usable; otherwise, or when the bearer is
    /// answered 401, the refresh token goes in the body, as /auth/refresh takes
    /// it, and the server revokes exactly that session and issues nothing. It
    /// used to send the bearer alone: an expired access token (an hour after
    /// the last request) got a 401 and the session lived on the server until it
    /// expired.
    func signOut(_ tokens: SignOutTokens) async {
        switch SignOutRevocation.plan(for: tokens, now: Date()) {
        case .nothing:
            return
        case .refreshToken:
            break
        case .bearerThenRefreshTokenOn401:
            let status = await postLogout(bearer: tokens.accessToken, refreshToken: nil)
            guard SignOutRevocation.refreshTokenAfterBearer(status: status,
                                                            hasRefreshToken: !(tokens.refreshToken ?? "").isEmpty) else {
                return
            }
        }
        _ = await postLogout(bearer: nil, refreshToken: tokens.refreshToken)
    }

    /// One `POST /auth/logout`: the HTTP status, or nil with no answer. The
    /// client header comes from the session configuration, as for every call.
    private func postLogout(bearer: String?, refreshToken: String?) async -> Int? {
        guard let url = URL(string: "/auth/logout", relativeTo: baseURL),
              url.scheme?.lowercased() == "https" else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let refreshToken, !refreshToken.isEmpty {
            request.httpBody = try? encoder.encode(RefreshBody(refresh_token: refreshToken))
        }
        guard let answer = try? await session.data(for: request) else { return nil }
        return (answer.1 as? HTTPURLResponse)?.statusCode
    }

    /// Shared response handling for `/auth/login/desktop`,
    /// `/auth/login/anonymous` and `/auth/native/exchange`: either a full
    /// token pair or a pending 2FA challenge. Note the mixed casing is the
    /// wire contract — `tokens.access_token` snake_case, `requiresTwoFactor`
    /// camelCase.
    private func parseAuthResponse(_ data: Data) throws -> LoginResult {
        let parsed = try decoder.decode(AuthTokensResponse.self, from: data)
        if parsed.requiresTwoFactor == true, let challenge = parsed.challengeToken, !challenge.isEmpty {
            return .twoFactorRequired(challengeToken: challenge)
        }
        guard parsed.ok != false,
              let tokens = parsed.tokens,
              !tokens.accessToken.isEmpty, !tokens.refreshToken.isEmpty else {
            // Client-minted sentinel on a 2xx body — NOT a credential rejection.
            throw APIError.serverMessage("Unexpected server response (no tokens)", status: nil)
        }
        return .success(TokenPairData(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken))
    }

    /// - Parameter password: the account password, required by the backend for
    ///   accounts that HAVE one. Pass `nil`/empty for SSO and anonymous accounts
    ///   (no hash on file) — the backend skips the check for those.
    /// - Parameter twoFactorCode: owner item 85 — a 6-digit TOTP or a backup
    ///   code, sent once the server has answered `two_factor_required`.
    /// - Parameter appleAuthorizationCode: owner item 97 — a fresh Sign in with
    ///   Apple code, so the backend can revoke the app's Apple tokens.
    /// - Parameter appleIdentityToken: MR-179 / MR-2627 — with `appleNonce`,
    ///   the nonce the server issued (`deletionAppleNonce(begunIn:)`). Sent
    ///   together or not at all (`DeleteAccountBody`), and sent ONCE
    ///   (`DeletionSend`).
    /// - Parameter begunIn: the session of the tap. The deletion goes out with
    ///   that session's sign-in or not at all. Whether its answer may change
    ///   anything on the device is the caller's to ask
    ///   (`DeletionSession.answer(to:)`).
    /// - Returns: the App Store / Google Play subscriptions the server reports
    ///   as STILL BILLING after the erasure (audit 2026-09-29, A-8 / C-9):
    ///   deleting the account cannot cancel them, so the caller tells the user
    ///   where to. Empty when there are none or the backend predates the field.
    /// - Throws: `DeletionRefusal` for the server's proof and two-factor
    ///   refusals; `DeletionStepUpFailure` for a 429 (with its wait), a 503
    ///   `step_up_unavailable` and a stale token on a deletion that carried the
    ///   Apple proof; `DeletionSessionOver` in place of a request once the
    ///   session of the tap is over; every other failure as before.
    @discardableResult
    func deleteAccount(password: String?,
                       twoFactorCode: String? = nil,
                       appleAuthorizationCode: String? = nil,
                       accountNumber: String? = nil,
                       emailCode: String? = nil,
                       appleIdentityToken: String? = nil,
                       appleNonce: String? = nil,
                       begunIn: DeletionSession) async throws -> [StoreSubscriptionStillBilling] {
        // AUDIT-M-DRIFT: there is no `/auth/account` route. Erasure lives on the
        // GDPR controller at `@Controller('api/v1/gdpr')` + `@Delete('delete')`.
        // api.birdo.app proxies to Nest verbatim (no `uri strip_prefix /api` in
        // that Caddy site block), so the `api/v1/gdpr` in the controller path is
        // real and must be sent — this is NOT a double prefix.
        //
        // 401s on this route come from TWO distinct layers (gdpr.controller.ts):
        //   1. JwtAuthGuard rejects an EXPIRED access token BEFORE the handler
        //      runs — recoverable, needs a refresh-then-retry.
        //   2. The handler itself throws 401 ("Password confirmation is
        //      required" / "Incorrect password") for a password account — a
        //      BUSINESS refusal.
        // Finding #217: treating BOTH as terminal dead-ended an expired token,
        // so erasure was impossible for anyone whose access token had aged out
        // (the common case). A deletion without the nonce therefore renews the
        // session on the GUARD's 401 (case 1) and is sent once more, reaching
        // the real checks. Case 2 is told apart by its body (`details.stepUp`
        // or a sentence other than "Unauthorized", `DeletionWire`) and is the
        // answer: "Incorrect password", with no wasted rotation.
        //
        // MR-2627 (birdo-web #987): a deletion that carries the server's nonce
        // is never sent twice. The server takes the nonce when it checks the
        // `apple_reauth` factor, and a refused check spends it; the app cannot
        // tell whether that happened, so a resend could be an
        // `apple_reauth_invalid` charged to the account's 5 attempts per 15
        // minutes. Its guard 401 is the answer: the caller fetches a new nonce
        // (which renews the session) and asks Apple again. The handler's own
        // 401s (the password check, "Unable to verify identity") are never
        // resent, with or without a proof (review of #688, M1). `DeletionSend`
        // holds these rules, and reads the access token stored when each
        // request is sent, never an older copy and never another session's.
        let deletion = DeleteAccountBody(password: password,
                                         twoFactorCode: twoFactorCode,
                                         appleAuthorizationCode: appleAuthorizationCode,
                                         accountNumber: accountNumber,
                                         emailCode: emailCode,
                                         appleIdentityToken: appleIdentityToken,
                                         appleNonce: appleNonce)
        let body = try encoder.encode(deletion)
        // SEC: as for every request, never a non-HTTPS one.
        guard let url = URL(string: DeletionSend.path, relativeTo: baseURL),
              url.scheme?.lowercased() == "https" else {
            throw APIError.invalidURL
        }
        // Owner item 85 / MR-179: the refusals are told apart by their CODE
        // (DeletionRefusal, DeletionStepUpFailure), which the generic error
        // mapping would throw away with the body.
        let answer = try await DeletionSend.send(
            deletion,
            encoded: body,
            url: url,
            in: begunIn,
            over: self,
            otherError: { failed, afterRenewal -> Error in
                // As every other call: a 401 after the renewal is `.unauthorized`.
                // DeletionSend has already named the guard's 401 there
                // (`.sessionEnded`, review of #695 L1) and the handler's other
                // 401s, so this one is the password check: "Incorrect password".
                if afterRenewal && failed.status == 401 { return APIError.unauthorized }
                return APIClient.error(status: failed.status, body: failed.body)
            }
        )
        let response = answer.body
        // MR-179: a 202 hold is never a deletion, whatever asked for it: no
        // identity reset, no sign-out. The caller shows the hold.
        switch DeletionHold.classifySuccess(status: answer.status, body: response) {
        case .deletion: break
        case .held(let pending): throw DeletionHoldRefusal.alreadyPending(pending)
        case .unreadableHold: throw DeletionHoldRefusal.alreadyPending(nil)
        }
        // Nothing on the device changes here: the caller finishes a confirmed
        // erasure (`AuthViewModel.finishConfirmedDeletion`), the new device
        // identity included, and never once somebody else is signed in.
        //
        // Tolerant by design: the erasure has ALREADY happened, so an absent
        // field, an unexpected shape or an undecodable body must never turn
        // it into a thrown error. It simply means "nothing to report".
        return (try? decoder.decode(DeleteAccountResult.self, from: response))?
            .storeSubscriptionsStillBilling ?? []
    }

    /// MR-179 hold fallback (birdo-web #883): "Delete in 24 hours", for a user
    /// who cannot present the step-up factor (a lost account number). Same
    /// route, method and refusals as `deleteAccount`, with
    /// `stepUpMethod: "hold"`; the password and 2FA code still go where the
    /// account has them.
    ///
    /// - Returns: the hold, told apart by where it came from (MR-179 hold
    ///   origin): `.filed` for 202 `change_pending` (this request, this
    ///   session), `.alreadyPending` for 409 `change_already_pending` (filed
    ///   earlier, perhaps on the website or another device). NOT a deletion:
    ///   nothing local changes. No answer to a hold request is ever taken as
    ///   a deletion (review of #616): any other 2xx throws
    ///   `DeletionHoldRefusal.unexpectedAnswer`.
    /// - Throws: `DeletionRefusal` (2FA), `DeletionHoldRefusal` (409
    ///   `hold_unavailable`, 429 `too_many_attempts`, 503
    ///   `step_up_unavailable`, an already-pending hold the body does not
    ///   name, an unexpected 2xx), `DeletionSessionOver` in place of a request
    ///   once the session of the tap (`begunIn`) is over, or the generic errors.
    func requestDeletionHold(password: String?, twoFactorCode: String?,
                             begunIn: DeletionSession) async throws -> DeletionHoldAnswer {
        let body = try encoder.encode(
            DeleteAccountBody(password: password, twoFactorCode: twoFactorCode, stepUpMethod: DeletionHold.method)
        )
        let answer: (data: Data, status: Int)
        do {
            answer = try await performRequestAnswer(
                method: "DELETE",
                path: "/api/v1/gdpr/delete",
                body: body,
                authenticated: true,
                refreshOn401: true,
                // Only the guard's 401 renews and sends again, as for the
                // deletion (`DeletionSend`): a wrong password is checked once.
                onlyOnTheGuards401: true,
                // The proof refusals, a 409 naming the hold (an answer, not
                // filed by this request: `DeletionHoldNamed`), then the hold's
                // own 409 / 429 / 503. Pinned by HeldDeletionOriginTests.
                refusal: DeletionHold.holdRequestRefusal,
                begunIn: begunIn
            )
        } catch let named as DeletionHoldNamed {
            return named.answer
        }
        // A 2xx naming a hold: this request filed it (`.filed`).
        guard let filed = DeletionHold.holdRequestAnswer(status: answer.status, body: answer.data) else {
            throw DeletionHoldRefusal.unexpectedAnswer
        }
        return filed
    }

    /// MR-179: the account's deletion on hold (`GET /auth/pending-changes`,
    /// birdo-web step-up.controller.ts), or nil when there is none. Throws
    /// when the answer is not the list, so the caller keeps what it shows.
    func pendingDeletion() async throws -> PendingDeletion? {
        let data = try await get(path: "/auth/pending-changes")
        guard let listed = DeletionHold.accountDeletion(inPendingChanges: data) else {
            throw APIError.invalidResponse
        }
        return listed
    }

    /// MR-179: cancel a held change (`POST /auth/pending-changes/:id/cancel`,
    /// no body, no step-up). True when this call cancelled it; false for 404
    /// `pending_change_not_found`: already gone, the caller reads the list again.
    func cancelPendingChange(id: String) async throws -> Bool {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
        do {
            _ = try await post(path: "/auth/pending-changes/\(escaped)/cancel", body: nil, authenticated: true,
                               refusal: { status, _ -> Error? in
                                   if status == 404 { return PendingChangeGone() }
                                   return nil
                               })
            return true
        } catch is PendingChangeGone {
            return false
        }
    }

    /// MR-2589 (owner 2026-11-24, "never refresh at sign-out"): the deletion
    /// hold read of the Sign Out flow: the confirmation's opening read,
    /// Profile's check before Sign out and the read after a cancel-first.
    /// ONE `GET /auth/pending-changes` with `bearer` (the access token on
    /// file, read by the caller), never a refresh on its 401, and not sent
    /// without a usable access token. Either way it throws
    /// `SignOutHoldRequestRefusal`, never `APIError.unauthorized`: the
    /// confirmation says it could not check, and a deliberate Sign Out is
    /// never ended as an expired session. Desktop #475's
    /// `list_pending_changes_for_sign_out`. Otherwise as `pendingDeletion()`.
    func pendingDeletionForSignOut(bearer: String?) async throws -> PendingDeletion? {
        let answer = try await signOutHoldRequest(method: "GET", path: "/auth/pending-changes", bearer: bearer)
        guard (200...299).contains(answer.status) else {
            throw SignOutHoldRequestRefusal.refused(status: answer.status)
        }
        guard let listed = DeletionHold.accountDeletion(inPendingChanges: answer.data) else {
            throw APIError.invalidResponse
        }
        return listed
    }

    /// MR-2589: a sign-out's cancel-first, for a hold this session filed.
    /// ONE `POST /auth/pending-changes/:id/cancel` with `bearer`, never a
    /// refresh on its 401, and not sent without a usable access token
    /// (`SignOutHoldRequestRefusal`: the sign-out then stops with Try again /
    /// Sign out anyway). True when it cancelled; false for 404, gone already,
    /// as `cancelPendingChange(id:)`. Desktop #475's
    /// `cancel_pending_change_for_sign_out`.
    func cancelPendingChangeForSignOut(id: String, bearer: String?) async throws -> Bool {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
        let answer = try await signOutHoldRequest(method: "POST", path: "/auth/pending-changes/\(escaped)/cancel",
                                                  bearer: bearer)
        if answer.status == 404 { return false }
        guard (200...299).contains(answer.status) else {
            throw SignOutHoldRequestRefusal.refused(status: answer.status)
        }
        return true
    }

    /// MR-2589: one request of the Sign Out flow's hold check, sent once with
    /// `bearer` over the pinned session (its configuration adds the client
    /// headers), never through `performRequest`, so nothing refreshes on its
    /// 401. Not sent when `bearer` is no usable access token
    /// (`SignOutRevocation.accessTokenUsable`, 30 s skew), the rule of the
    /// peer release (`releasePeerForSignOut`). URLSession's idle timeout is
    /// `SignOutRevocation.peerReleaseTimeout`; the callers bound their own
    /// waits (`SignOutHold.readWait`).
    private func signOutHoldRequest(method: String, path: String,
                                    bearer: String?) async throws -> (data: Data, status: Int) {
        guard let bearer, SignOutRevocation.accessTokenUsable(bearer, now: Date()) else {
            throw SignOutHoldRequestRefusal.notSent
        }
        guard let url = URL(string: path, relativeTo: baseURL), url.scheme?.lowercased() == "https" else {
            throw APIError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = SignOutRevocation.peerReleaseTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        return (data, http.statusCode)
    }

    /// What deleting the account will and will not stop: the App Store /
    /// Google Play subscriptions that keep billing, and whether a web
    /// subscription is cancelled (`GET /api/v1/gdpr/delete/preflight`, same
    /// controller and auth as `deleteAccount`). Read-only. The deletion dialog
    /// calls it when it opens so it can name the stores BEFORE the user
    /// confirms (second-pass #9); a throw simply leaves the static warning.
    func deletionPreflight() async throws -> DeletionPreflight {
        let data = try await get(path: "/api/v1/gdpr/delete/preflight")
        return try decoder.decode(DeletionPreflight.self, from: data)
    }

    /// MR-179: e-mail the one-time deletion code to an SSO account (no
    /// password, no 2FA): `POST /api/v1/gdpr/delete/code`, no body. 429 past
    /// 3 sends an hour, 503 when the mail could not be sent.
    func sendDeletionCode() async throws -> DeletionCodeSent {
        let data = try await post(path: "/api/v1/gdpr/delete/code", body: nil, authenticated: true)
        return (try? decoder.decode(DeletionCodeSent.self, from: data)) ?? DeletionCodeSent(sentTo: nil)
    }

    /// MR-2627 (birdo-web #987): the single-use nonce for the Sign in with
    /// Apple step of a deletion, issued to THIS session for 300 s:
    /// `POST /api/v1/gdpr/delete/apple-nonce`, authenticated, no body, as
    /// `sendDeletionCode`. A 401 renews the session and asks once more, as for
    /// any call (issuing again only replaces the session's pending nonce).
    /// Every other failure throws a `DeletionAppleNonceFailure` (or the
    /// transport's error): there is never a nonce made on the device instead.
    /// Asked for in the session the deletion was begun in (`begunIn`) or not at
    /// all: `DeletionSessionOver`.
    func deletionAppleNonce(begunIn: DeletionSession) async throws -> DeletionAppleNonce {
        let answer = try await performRequestAnswer(
            method: "POST",
            path: DeletionAppleNonce.path,
            body: nil,
            authenticated: true,
            refusalWithRetryAfter: { status, data, retryAfter -> Error? in
                // 429 carries its wait in Retry-After (RateLimitGuard).
                return DeletionAppleNonceFailure.classify(status: status, retryAfterHeader: retryAfter, body: data)
            },
            begunIn: begunIn
        )
        guard let issued = DeletionAppleNonce.decode(answer.data) else {
            throw DeletionAppleNonceFailure.unreadable
        }
        return issued
    }

    // MARK: - Servers

    func fetchServers() async throws -> [ServerInfo] {
        // AUDIT-M-DRIFT: VpnController is mounted at `/vpn`, so the listing is
        // `/vpn/servers` — `/servers` 404'd. Mirrors Android `BirdoApi.getServers`.
        let data = try await get(path: "/vpn/servers")
        return try decoder.decode([ServerInfo].self, from: data)
    }

    /// Public, UNAUTHENTICATED location list — `GET /vpn/locations`
    /// (backend `PublicVpnController`, no guard, 60 s server-side cache).
    ///
    /// This is what makes the guest shell honest: `GET /vpn/servers` is
    /// per-account (it is behind `JwtAuthGuard` and its `accessible` flag is
    /// computed from THIS user's plan), so it cannot be shown signed out. The
    /// public endpoint carries no per-user data at all — city, country, node
    /// count, ONLINE/MAINTENANCE — which is exactly the browsable location
    /// list a signed-out user is entitled to see (5.1.1(v)).
    func fetchPublicLocations() async throws -> [PublicLocation] {
        let data = try await performRequest(method: "GET",
                                            path: "/vpn/locations",
                                            body: nil,
                                            authenticated: false,
                                            refreshOn401: false)
        return try decoder.decode(PublicLocationsEnvelope.self, from: data).locations
    }

    // MARK: - VPN Config

    /// BirdoShield (D18): the persisted per-device DNS-filtering opt-in.
    /// UserDefaults key `ConnectWire.dnsFilteringDefaultsKey`, written by
    /// SettingsViewModel; an absent key is OFF (the opt-in default), so a
    /// fresh install and a user who never touched the toggle both send the
    /// pre-D18 connect body.
    ///
    /// Owner 2026-11-13: ANDed with the last-known fleet gate, so a preference
    /// set while the gate was on is not sent while it is off or not known.
    private static func dnsFilteringEnabled(gateOn: Bool) -> Bool {
        UserDefaults.standard.bool(forKey: ConnectWire.dnsFilteringDefaultsKey) && gateOn
    }

    /// The last-known BirdoShield FLEET gate (`ConnectWire.dnsFilteringGateDefaultsKey`),
    /// read ONCE per connect request: the body is built under it and the
    /// returned config carries it (`VPNConnectionConfig.dialedShieldGate`,
    /// MR-2373), so the session knows which gate it was dialled under.
    private static var dnsFilteringGateOn: Bool {
        UserDefaults.standard.bool(forKey: ConnectWire.dnsFilteringGateDefaultsKey)
    }

    /// `rebuildOf`: the server-side key the LIVE tunnel is riding (Mobile-Client
    /// #159). When set, the body carries `rebuild: true` + `currentKeyId` and
    /// the request is travelling THROUGH the tunnel it is about to replace, so
    /// the backend defers that ONE key's eviction until the new peer handshakes
    /// instead of tearing it down mid-request. The response's `deferredKeyId`
    /// echoes the key when the deferral was honoured. A backend that predates
    /// the fields 400s them by name — see `APIError.isRebuildFieldRejection`.
    func getConnectConfig(serverId: String, rebuildOf currentKeyId: String? = nil) async throws -> VPNConnectionConfig {
        // AUDIT-C1: attach a per-connect ML-KEM-1024 client public key so the
        // server can encapsulate against it and ship the ciphertext back in
        // `rosenpassPublicKey` for true bilateral PQ PSK derivation (MR-703:
        // `BirdoPQManager` makes a NEW keypair on each call and keeps only its
        // in-memory hand-off; nothing is persisted). If the call returns nil we
        // proceed without PQ rather than block the connect.
        // Post-quantum protection is ON by default; user can disable it via the
        // Quantum Protection toggle. Read the raw stored value so an absent key
        // (fresh install) defaults true regardless of view-model init order.
        let quantumEnabled = UserDefaults.standard.object(forKey: "quantum_protection") as? Bool ?? true
        let pqPk = quantumEnabled ? BirdoPQManager.shared.clientPublicKeyBase64() : nil
        // Distinguish "user turned PQ off" from "PQ is on but we could not produce
        // a key". Both used to yield nil and therefore silently STOP requesting
        // post-quantum protection, so a keypair failure downgraded the session
        // while the UI still showed Quantum Protection enabled. Android hard-errors
        // here; iOS was the outlier.
        if quantumEnabled && pqPk == nil {
            throw APIError.quantumKeyUnavailable
        }
        // MR-2374: a request that ends before it returns a config (refused,
        // failed, undecodable) takes its pair with it; one that returns hands
        // the key to the config, and the dial ends the pair from there.
        var pairHandedToConfig = false
        defer { if !pairHandedToConfig { BirdoPQManager.shared.discardHandOff(publicKey: pqPk) } }
        // BirdoShield (D18): per-device DNS filtering, OFF unless the user
        // switched it on (SettingsViewModel persists the same key). Read
        // the raw store at dial time, like quantum above, so the flag a
        // reconnect carries is the one the user set — not a stale VM copy.
        let shieldGateOn = Self.dnsFilteringGateOn
        let dnsFilteringEnabled = Self.dnsFilteringEnabled(gateOn: shieldGateOn)
        // Generate the WireGuard keypair on-device; send only the public key.
        let wg = WireGuardKeypair.generate()
        // AUDIT-M-DRIFT: the field is `serverNodeId` (ConnectDto), not `serverId`.
        // The global ValidationPipe is configured `forbidNonWhitelisted: true`
        // (backend/src/main.ts:167), so an unknown `serverId` did NOT get
        // silently stripped — it was REJECTED with a 400 ("property serverId
        // should not exist"), i.e. every connect failed outright.
        let body = try encoder.encode(
            ConnectBody(
                serverNodeId: serverId,
                deviceId: await deviceContext().id,
                clientPublicKey: wg.publicKey,
                quantumProtection: pqPk == nil ? nil : true,
                pqClientPublicKey: pqPk,
                pqClientCanDecapsulate: pqPk == nil ? nil : true,
                rebuild: currentKeyId == nil ? nil : true,
                currentKeyId: currentKeyId,
                // Off is ABSENT, never `false` — see ConnectBody.dnsFiltering.
                dnsFiltering: dnsFilteringEnabled ? true : nil
            )
        )
        let data = try await performRequest(
            method: "POST",
            path: "/vpn/connect",
            body: body,
            authenticated: true,
            // MR-1948: the retryable 503s (`psk_delivery_unavailable`,
            // `quota_check_unavailable`) are told apart by their CODE and carry
            // `details.retryAfterSeconds`, both of which the generic mapping
            // would throw away with the body. MR-1661: so does the 426's
            // `details` (the versions and the update link).
            refusal: { status, errorBody in
                if let retryable = RetryableConnectRefusal.classify(status: status, body: errorBody) {
                    return retryable
                }
                return UpdateRequiredRefusal.classify(status: status, body: errorBody)
            }
        )
        var config = try decodeConnectResult(data)
        // The private key never came from the server — use the on-device one.
        config.privateKey = wg.privateKey
        config.dialedShieldGate = shieldGateOn
        config.pqUploadedKey = pqPk
        pairHandedToConfig = true
        return config
    }

    /// `rebuildOf`: see `getConnectConfig`. The multi-hop schema is `.strict()`,
    /// so an older backend 400s these fields via zod's `details.formErrors`
    /// rather than class-validator's `message` — both are classified.
    func getMultiHopConfig(entryId: String, exitId: String, rebuildOf currentKeyId: String? = nil) async throws -> VPNConnectionConfig {
        // AUDIT-M-DRIFT: route is `@Post('multi-hop/connect')` and the zod schema
        // (`multiHopConnectSchema`) is `.strict()` with `entryNodeId`/`exitNodeId`.
        // The old `/vpn/multi-hop` + `entryId`/`exitId` 404'd, and would have 400'd
        // on the unknown keys even at the right path.
        let quantumEnabled = UserDefaults.standard.object(forKey: "quantum_protection") as? Bool ?? true
        let pqPk = quantumEnabled ? BirdoPQManager.shared.clientPublicKeyBase64() : nil
        // Distinguish "user turned PQ off" from "PQ is on but we could not produce
        // a key". Both used to yield nil and therefore silently STOP requesting
        // post-quantum protection, so a keypair failure downgraded the session
        // while the UI still showed Quantum Protection enabled. Android hard-errors
        // here; iOS was the outlier.
        if quantumEnabled && pqPk == nil {
            throw APIError.quantumKeyUnavailable
        }
        // MR-2374: see getConnectConfig.
        var pairHandedToConfig = false
        defer { if !pairHandedToConfig { BirdoPQManager.shared.discardHandOff(publicKey: pqPk) } }
        // BirdoShield (D18) — the multi-hop twin of getConnectConfig's read.
        let shieldGateOn = Self.dnsFilteringGateOn
        let dnsFilteringEnabled = Self.dnsFilteringEnabled(gateOn: shieldGateOn)
        // Generate the WireGuard keypair on-device; send only the public key.
        let wg = WireGuardKeypair.generate()
        let body = try encoder.encode(
            MultiHopBody(
                entryNodeId: entryId,
                exitNodeId: exitId,
                deviceId: await deviceContext().id,
                clientPublicKey: wg.publicKey,
                quantumProtection: pqPk == nil ? nil : true,
                pqClientPublicKey: pqPk,
                pqClientCanDecapsulate: pqPk == nil ? nil : true,
                rebuild: currentKeyId == nil ? nil : true,
                currentKeyId: currentKeyId,
                dnsFiltering: dnsFilteringEnabled ? true : nil
            )
        )
        let data = try await performRequest(
            method: "POST",
            path: "/vpn/multi-hop/connect",
            body: body,
            authenticated: true,
            // MR-1948: birdo-web throws the retryable 503
            // `psk_delivery_unavailable` from this route too. Same hook as
            // getConnectConfig, so both retryable codes, and the 426 version
            // floor (MR-1661), are read on both routes.
            refusal: { status, errorBody in
                if let retryable = RetryableConnectRefusal.classify(status: status, body: errorBody) {
                    return retryable
                }
                return UpdateRequiredRefusal.classify(status: status, body: errorBody)
            }
        )
        var config = try decodeConnectResult(data)
        // The private key never came from the server — use the on-device one.
        config.privateKey = wg.privateKey
        config.dialedShieldGate = shieldGateOn
        config.pqUploadedKey = pqPk
        pairHandedToConfig = true
        return config
    }

    /// The access token on file, for a sign-out that must read it before the
    /// keychain wipe, and for an ordinary Disconnect (MR-2532,
    /// `releasePeerForSignOut`).
    var storedAccessToken: String? { keychain.accessToken }

    /// MR-2532, owner decision 2026-11-24 ("never refresh at sign-out"): the
    /// sign-out's peer release. ONE `DELETE /vpn/connections/{keyId}` with
    /// `bearer`, never a refresh on its 401, at most
    /// `SignOutRevocation.peerReleaseTimeout` in all (MR-2613, D-3:
    /// `timeoutInterval` alone is URLSession's idle timeout, not a total, so
    /// `SignOutRevocation.bounded` cancels it). `AuthViewModel.logout` awaits
    /// it before the server half, in one task. Nothing is sent when `bearer`
    /// is already unusable (expired, or none): the server's stale-connection
    /// sweep frees the slot in about 5-10 minutes. A refresh here could
    /// replay a token a lost refresh already consumed, which the server reads
    /// as theft and answers by revoking every session and every WireGuard
    /// peer of the account. Never throws.
    ///
    /// Every other release beside a tunnel that is taken down, an ordinary
    /// Disconnect's too, is this one as well (`VpnViewModel.releaseServerSlot`).
    /// A renewal already on its way is not touched by it.
    func releasePeerForSignOut(keyId: String, bearer: String?) async {
        guard SignOutRevocation.releasesPeer(bearer: bearer, now: Date()), let bearer else { return }
        let encoded = keyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? keyId
        guard let url = URL(string: "/vpn/connections/\(encoded)", relativeTo: baseURL),
              url.scheme?.lowercased() == "https" else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = SignOutRevocation.peerReleaseTimeout
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let release = request
        let session = self.session
        await SignOutRevocation.bounded(SignOutRevocation.peerReleaseTimeout) {
            _ = try? await session.data(for: release)
        }
    }

    /// Release the server-side WireGuard peer for a connection. The backend keeps
    /// the peer (and the user's connection slot) alive until this is called —
    /// tearing down only the local tunnel leaks the slot until it is evicted.
    /// It renews the session on a 401: for a key this device does not ride, of a
    /// rebuild in place (`VpnViewModel.release`). The key of a tunnel that is
    /// taken down goes with `releasePeerForSignOut`.
    func disconnect(keyId: String) async throws {
        _ = try await performRequest(
            method: "DELETE",
            path: "/vpn/connections/\(keyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? keyId)",
            body: nil,
            authenticated: true
        )
    }

    /// Both connect routes answer HTTP 2xx with `{ success: false, message }` for
    /// user-actionable refusals (device cap, out-of-plan node, node offline). Pull
    /// the message out instead of surfacing an opaque JSON decoding failure.
    ///
    /// REBUILD (Mobile-Client #159): a `rebuild: true` request the server
    /// refuses BEFORE touching anything carries `rebuildRefused` beside
    /// `success:false` (birdo-web `VpnService.rebuildRefusal`). That is the
    /// one envelope with a machine-readable reason, and the reason decides
    /// whether the live tunnel is kept or rebuilt disconnect-first, so it is
    /// thrown as its own type — `RebuildRefusedError`, classified by
    /// `RebuildRefusal.event(forCode:)` — never folded into `.serverMessage`,
    /// whose text is backend copy nobody may match on. This is NOT the
    /// old-backend 400 (that is `APIError.isRebuildFieldRejection`, matched
    /// by fragment in `RebuildFieldRejection`); a backend that predates
    /// `rebuild` never answers this shape.
    ///
    /// MR-139: every other refusal is a `ConnectRefusedError`, keyed on the
    /// typed `refusalReason` (device cap, plan, quota, a full or unavailable
    /// server), never on the wording. Without a reason (an older backend) or
    /// with one newer than this build it reads exactly as before: the
    /// server's sentence. ConnectRefusal.swift holds the rule.
    private func decodeConnectResult(_ data: Data) throws -> VPNConnectionConfig {
        if let envelope = try? decoder.decode(ConnectEnvelope.self, from: data),
           envelope.success == false {
            if let code = envelope.rebuildRefused, !code.isEmpty {
                let message = envelope.message ?? ConnectRefusedError.genericMessage
                throw RebuildRefusedError(code: code, message: message)
            }
            // Carried on a 2xx, so there is no error status to attribute.
            throw ConnectRefusedError.classify(
                message: envelope.message,
                refusalReason: envelope.refusalReason,
                quotaExceeded: envelope.quotaExceeded ?? false,
                accountRestriction: envelope.accountRestriction
            )
        }
        return try decoder.decode(VPNConnectionConfig.self, from: data)
    }

    // MARK: - Subscription Stats & Heartbeat

    /// `GET /vpn/stats` — the CANONICAL subscription/plan source (there is no
    /// `/users/subscription` route). Powers plan gating, the Limit tab's usage
    /// meter and the Profile/Subscription current-plan cards. Callers cache
    /// ~30 s client-side (VpnViewModel does, mirroring Android's repository);
    /// do not poll it tighter.
    func fetchVpnStats() async throws -> VpnStats {
        let data = try await get(path: "/vpn/stats")
        return try decoder.decode(VpnStats.self, from: data)
    }

    /// `POST /vpn/heartbeat/{keyId}` — 30 s keepalive while connected, mirroring
    /// Android's `VpnManager.startHeartbeat`. The backend answers
    /// `{ valid, serverOnline, message?, reason, quota fields? }` (HeartbeatResult,
    /// HeartbeatWire.swift); `valid: false` means the connection
    /// was revoked server-side (free-tier eviction is silent by design — this
    /// heartbeat is the ONLY way a replaced client ever learns about it).
    func heartbeat(keyId: String) async throws -> HeartbeatResult {
        let data = try await performRequest(
            method: "POST",
            path: "/vpn/heartbeat/\(keyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? keyId)",
            body: nil,
            authenticated: true
        )
        return try decoder.decode(HeartbeatResult.self, from: data)
    }

    // MARK: - Port Forwarding

    /// AUDIT-M-DRIFT: the routes are `port-forwards` (plural) — the singular paths
    /// 404'd — and `createPortForwardSchema` is `.strict()` with a `protocol` key
    /// whose enum is lowercase `['tcp','udp']`. The old body sent `proto` with an
    /// upper-cased value, which failed validation twice over.
    func fetchPortForwards() async throws -> [PortForwardEntry] {
        let data = try await get(path: "/vpn/port-forwards")
        return try decoder.decode([PortForwardEntry].self, from: data)
    }

    func createPortForward(port: Int, proto: String) async throws -> PortForwardEntry {
        let body = try encoder.encode(
            PortForwardBody(internalPort: port, proto: proto.lowercased())
        )
        let data = try await post(path: "/vpn/port-forwards", body: body, authenticated: true)
        return try decoder.decode(PortForwardEntry.self, from: data)
    }

    func deletePortForward(id: String) async throws {
        _ = try await performRequest(
            method: "DELETE",
            path: "/vpn/port-forwards/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)",
            body: nil,
            authenticated: true
        )
    }

    // MARK: - App Store in-app purchase (Apple rail)

    /// `POST /payments/store/apple/purchase-token` — mint the `appAccountToken`
    /// that binds a StoreKit purchase to THIS Birdo account.
    ///
    /// THE CLIENT MUST NOT INVENT THIS UUID. If the client chose it, the client
    /// could choose someone else's and attach a purchase to an account the
    /// buyer does not own; minted server-side against the authenticated
    /// session, a client can only ever bind to the account it is already
    /// signed into. It is also the only channel Apple offers for identifying
    /// the buyer at all — Apple sends no Apple ID, no email and no stable user
    /// id, and a Birdo ANONYMOUS account has no email to fall back on. Apple
    /// then echoes this UUID back inside every signed transaction for that
    /// subscription, forever, which is what makes a reinstall re-bind to the
    /// same account.
    ///
    /// Idempotent server-side: repeated taps of Subscribe reuse the
    /// outstanding unconsumed token. Rate limited 20/60s.
    func mintApplePurchaseToken() async throws -> UUID {
        let data = try await performRequest(
            method: "POST",
            path: "/payments/store/apple/purchase-token",
            body: Data("{}".utf8),
            authenticated: true,
            structuredErrors: true
        )
        let parsed = try decoder.decode(ApplePurchaseTokenResponse.self, from: data)
        // Apple requires a UUID for appAccountToken and SILENTLY DROPS anything
        // else — a dropped token means the purchase arrives unattributable and
        // the entitlement is stranded, so refuse to start the purchase instead
        // of starting one we could not bind.
        guard let uuid = UUID(uuidString: parsed.appAccountToken) else {
            throw APIError.serverMessage(
                "Could not start the purchase: the server returned an unusable purchase token.",
                status: nil
            )
        }
        return uuid
    }

    /// `POST /payments/store/apple/link` — hand the server the JWS StoreKit
    /// signed, after a purchase and again for every entitlement found during
    /// Restore Purchases.
    ///
    /// The body deliberately carries NO plan, price or expiry: nothing the
    /// client says about what it bought is an input to what it gets. The server
    /// verifies Apple's signature and decides.
    ///
    /// Rate limited 20/60s. Refusals arrive with `details.code` — 409 for the
    /// ownership conflicts and 401 for APPLE_JWS_INVALID, which is why this
    /// call opts into `structuredErrors` and why `performRequest` exempts a
    /// CODED 401 from the refresh-and-retry path. See `StoreLinkRefusal.classify`.
    func linkAppleTransaction(signedTransaction: String) async throws -> AppleLinkResult {
        // The DTO is @MinLength(20)/@MaxLength(65536). A JWS is always far
        // longer than 20 characters, so a short one is a client bug we should
        // not spend a rate-limit token discovering.
        guard signedTransaction.count >= 20, signedTransaction.count <= 65_536 else {
            throw APIError.serverMessage(
                "Could not confirm this purchase: the App Store receipt was unusable.",
                status: nil
            )
        }
        let body = try encoder.encode(AppleLinkBody(signedTransaction: signedTransaction))
        let data = try await performRequest(
            method: "POST",
            path: "/payments/store/apple/link",
            body: body,
            authenticated: true,
            structuredErrors: true
        )
        return try decoder.decode(AppleLinkResult.self, from: data)
    }

    // MARK: - Session Invalidation

    /// Fence every in-flight/late token write against a sign-out that already
    /// happened. AuthViewModel.completeLocalLogout() calls this AFTER
    /// keychain.clear(): it bumps the session generation so a refresh whose
    /// network call was already in flight drops its rotated pair instead of
    /// re-persisting valid tokens over the wiped keychain (finding #1).
    /// The session's refresh wait, backoff and retry owed go with it (L1,
    /// `RefreshCoordinator.forgetSession`).
    func invalidateSession() async {
        await sessionGeneration.bump()
        await refreshActor.forgetSession()
    }

    /// L1 (review of #653): a sign-in stored a new session's pair. It owes
    /// nothing to a refresh wait, a backoff or a retry the last session earned,
    /// with or without a sign-out first. AuthViewModel calls this right after
    /// each sign-in's keychain save, before the session's first request.
    /// MR-2613 (D-2): it is also what ends a sign-out's latch.
    func beginSession() async {
        endedSessionReason.record(nil)
        await refreshActor.forgetSession()
        await refreshActor.endSignOut()
    }

    /// MR-2613 (D-2, review of #475 / #666): the sign-out has begun.
    /// `VpnViewModel.disconnectForSignOut` calls this first, before the
    /// teardown. From now until the next sign-in (`beginSession`), nothing
    /// refreshes: a dial's `/vpn/connect` or a heartbeat still out gets no
    /// refresh on its 401 (`RefreshCoordinator.refresh` throws
    /// `CancellationError`, which ends nothing), and the foreground owes no
    /// retry. The sign-out's own requests never refresh anyway.
    func beginSignOut() async {
        await refreshActor.beginSignOut()
    }

    // MARK: - Token Refresh

    /// MR-1771 / MR-2500: the app came to the foreground. A refresh the server
    /// held (429) or that is backing off (403, 5xx, no answer) is retried now,
    /// with the same token and through the same single-flight coordinator,
    /// once its wait is over: never sooner, and never on a timer. Nothing is
    /// sent when no retry is owed. Throws what the refresh throws
    /// (`.unauthorized` only for a 401).
    func retryHeldRefresh() async throws {
        // #671 review (MR-2580): coming to the foreground, a pair a refresh
        // rotation could only keep in memory goes to the keychain, if it will
        // take it now.
        keychain.persistPendingSession()
        guard await refreshActor.retryIsDue() else { return }
        try await refreshActor.refresh { [weak self] in
            try await self?.refreshTokens()
        }
    }

    private func refreshTokens() async throws {
        // #671 review (MR-2580): a pair kept in memory goes in first, if the
        // keychain takes it now. Then the token to present: the pair kept in
        // memory, or the stored one, never one the fence marks spent
        // (`SessionTokenVault`). A fenced token with nothing newer reads as
        // none, so this throws before any request and the caller signs out.
        keychain.persistPendingSession()
        guard let refresh = keychain.refreshToken else {
            throw APIError.unauthorized
        }
        // Capture the session generation BEFORE the network call so we can tell
        // whether a logout landed while the refresh was in flight.
        let generationAtStart = await sessionGeneration.current
        // AUDIT-M-DRIFT: the backend reads `refresh_token` (snake_case) from the
        // body for X-Desktop-Client callers and answers
        // `{ ok, access_token, refresh_token, expires_in }` — not the camelCase
        // pair this used to send and expect. Mirrors Android `RefreshRequest`.
        let body = try encoder.encode(RefreshBody(refresh_token: refresh))
        // Perform the refresh WITHOUT the generic error mapping so we can read
        // the raw HTTP status. Classification is load-bearing (finding #1b):
        // only a definitive 401 from /auth/refresh may become .unauthorized
        // (→ sign-out, keychain wipe); URLError / 403 / 429 / 5xx / pin-cancel
        // are TRANSIENT and must propagate as their own errors so a valid
        // 30-day refresh token is KEPT, and presented again once the wait is
        // over (MR-1771, MR-2500; RefreshAnswer.swift).
        let answer: (Data, HTTPURLResponse)
        do {
            // Without an answer the same token is presented again, once or
            // twice, while the server does not take a spent one for a theft
            // yet (RenewalTries). An answer of any status ends that. Every
            // request has the whole RenewalLimit.
            answer = try await RenewalTries.startingNow().answer(
                ask: { try await rawRefreshRequest(body: body) },
                lost: {
                    // Noted before the next try goes out: a 401 to that one may
                    // come from the token this one spent (`endedInDoubt`).
                    await refreshActor.backOff(serverWait: nil)
                    startOnANewConnection()
                },
                mayAskAgain: {
                    let signingOut = await refreshActor.signingOut
                    let generation = await sessionGeneration.current
                    return !signingOut && generation == generationAtStart && keychain.refreshToken == refresh
                })
        } catch {
            // MR-2500: no answer at all (a timeout, no network, a TLS or pin
            // failure), not to the further tries either. The token may well be
            // good: keep it, and back off before it is presented again.
            await refreshActor.backOff(serverWait: nil)
            throw error
        }
        let (data, http) = answer
        let tokens: RefreshTokensResponse
        switch RefreshAnswer.classify(status: http.statusCode,
                                      retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"),
                                      body: data) {
        case .rotated:
            // Lead decision L2 (2026-11-19): a 2xx whose pair cannot be read
            // keeps the session and HOLDS like no answer at all, and its error
            // surfaces; nothing retries before the wait is over. Before, it
            // started the backoff over and held nothing, so every request's
            // 401 sent the token again at once. Only a readable pair starts
            // the backoff over.
            do {
                tokens = try decoder.decode(RefreshTokensResponse.self, from: data)
            } catch {
                await refreshActor.backOff(serverWait: nil)
                throw error
            }
            await refreshActor.reset()
        case .dead:
            // The renewal before this one got no verdict, so this token may be
            // the one it used up.
            let afterAnOpenRenewal = await refreshActor.holdOff.retryOwed
            await refreshActor.reset()
            // MR-2581 (I5 of the #653 review): a 401 ends only the session it
            // answered, as on Android. A sign-out may have landed while this
            // refresh was on the wire, or a newer pair been stored (a sign-in,
            // a number rotation's commit): then the token that died is not the
            // stored one, nothing stored has ended, and the caller's retry
            // uses whatever is stored now. Otherwise the dead token is recorded
            // so the sign-out this 401 asks for (`logoutIfUnauthorized`) still
            // spares a pair stored before it runs.
            let generationAtAnswer = await sessionGeneration.current
            guard generationAtAnswer == generationAtStart,
                  keychain.refreshToken == refresh else {
                return
            }
            deadRefreshToken.record(refresh, afterAnOpenRenewal: afterAnOpenRenewal,
                                    namesAnotherReason: SignedOutReason.namesAnotherReason(in: data))
            endedSessionReason.record(SignedOutReason.named(in: data))
            throw APIError.unauthorized
        case .refused:
            // MR-1771: a 403 is not a verdict on the token (an infrastructure
            // block answers it too). The session and the keychain stay, and
            // the refresh backs off. The caller gets a transient 503, never
            // the 403: an auth failure must not read as a server refusing a
            // relay (lead, 2026-11-19; Android does the same).
            await refreshActor.backOff(serverWait: nil)
            throw APIError.httpError(503)
        case .rateLimited(let retryAfter):
            // MR-1771: the route's rate limit, answered before the token is
            // read. The session is kept, and no refresh is sent before the
            // server's wait is over.
            await refreshActor.hold(for: retryAfter)
            throw APIError.httpError(http.statusCode)
        case .unavailable(let retryAfter):
            // MR-2500: a 5xx (a deploy window, a session-store outage; once
            // the server half of MR-2500 lands, also a rotation that failed
            // and restored the token), a 426 or an unexpected status. The
            // session is kept, and the refresh backs off, never sooner than a
            // Retry-After the server sent (clamped to 1 s ... 60 s).
            await refreshActor.backOff(serverWait: retryAfter)
            throw APIError.httpError(http.statusCode)
        }

        // Compare-and-swap fence (finding #1): only persist if the session the
        // refresh belongs to still exists. Two things must hold —
        // (1) no logout invalidated the session while we were in flight
        //     (generation unchanged), and
        // (2) the refresh token on file is still the SAME one we presented (a
        //     concurrent clear() removed it; a sign-in or another rotation
        //     replaced it).
        // #671 review (MR-2580; P1, P2): both are decided INSIDE the keychain's
        // session lock, with the write (`KeychainService.saveRotation`,
        // Android's `sessionLock`): a sign-out or a sign-in can no longer land
        // between the check and the write, and what to do with a rotated pair
        // nobody will hold is decided there too, never by an early return.
        let generationNow = await sessionGeneration.current
        // The rotated refresh token replaces the old one; if the server omits
        // it, the presented token remains current. Answering with this pair
        // spent `refresh` on the server, so it is never stored again.
        switch keychain.saveRotation(accessToken: tokens.accessToken,
                                     refreshToken: tokens.refreshToken ?? refresh,
                                     expectingRefreshToken: refresh,
                                     sessionEnded: generationNow != generationAtStart) {
        case .stored, .keptInMemory:
            // `.keptInMemory`: the keychain refused the pair. This process
            // works on it in memory (so its requests do not 401 into another
            // rotation), the spent token is fenced and never presented, and the
            // pair is stored as soon as the keychain takes it.
            // MR-2581: either way the session on file is alive.
            deadRefreshToken.forget()
            return
        case .replaced:
            // P2: a session other than the one this refresh renewed is stored
            // (a sign-in since). Nothing was written, and the rotated pair is
            // never revoked: its revoke would end that session, its sign-in's
            // successor and the device's older sign-ins, never a later
            // sign-in (web #960, #992); nothing is revoked while a session is
            // stored anyway. The caller's retry uses that session.
            return
        case .ended:
            // P2, P3 (MR-2532): the session this refresh renewed has ended (a
            // sign-out landed while it was on the wire). Nothing was written.
            // The rotated pair is a live session nobody holds, and the
            // sign-out could only present the consumed token, which the server
            // refuses without a reuse response. So it is revoked here with the
            // refresh token it was handed, bearer-free (never a stored
            // session's bearer: Android's M1), and never through a refresh.
            // Whether a session is stored was decided by the vault under its
            // lock (`.replaced` or `.ended`), never by the generation alone,
            // whose bump runs after the wipe (review of #666, L3, L4), nor by
            // a keychain read outside the lock: `.ended` also revokes when the
            // generation moved and the wipe left the presented token stored.
            Task.detached { [weak self] in
                await self?.signOut(SignOutTokens(accessToken: nil, refreshToken: tokens.refreshToken ?? refresh))
            }
            return
        case .signedOut:
            // P4: nothing durable could fence the spent token, so the session
            // ends now rather than risk presenting it after a relaunch. The
            // dropped pair is revoked with ITS OWN refresh token, never the
            // stored ones (#666's Android M1), with no refresh (MR-2532), and
            // bearer-free (#666 review I1, MR-2683), as `.ended`'s revoke is:
            // the refresh token ends that session, its sign-in's successor and
            // the device's older sign-ins, never a later sign-in (web #960);
            // the bearer would end the account's whole lineage on the device.
            Task.detached { [weak self] in
                await self?.signOut(SignOutTokens(accessToken: nil, refreshToken: tokens.refreshToken ?? refresh))
            }
            throw APIError.unauthorized
        }
    }

    /// MR-2581: whether a sign-out for `.unauthorized` may wipe the session now
    /// on file (`storedRefreshToken`): not when a newer pair was stored after
    /// the refresh token that got the 401 (`DeadRefreshToken`).
    func mayEndStoredSession(storedRefreshToken: String?) -> Bool {
        deadRefreshToken.mayEndSession(stored: storedRefreshToken)
    }

    /// Whether the 401 that ended the session may come from a renewal whose
    /// answer was lost, and so says nothing about the account
    /// (`DeadRefreshToken`).
    func endedInDoubt(storedRefreshToken: String?) -> Bool {
        deadRefreshToken.endedInDoubt(stored: storedRefreshToken)
    }

    /// Whether the 401 that ended the session can be the work of an erasure
    /// (`DeadRefreshToken`). Asked while the session's token is still on file.
    func mayMeanErased(storedRefreshToken: String?) -> Bool {
        deadRefreshToken.mayMeanErased(stored: storedRefreshToken)
    }

    /// MR-3300: why the server ended the last session, once
    /// (`EndedSessionReason`). `AuthViewModel` asks right before the sign-out.
    func takeSignedOutReason() -> SignedOutReason? {
        endedSessionReason.take()
    }

    /// Fire `POST /auth/refresh` and return the raw body + response WITHOUT the
    /// generic status→APIError mapping, so `refreshTokens()` can classify the
    /// HTTP status precisely (definitive 401/403 vs transient 5xx). No auth
    /// header (the refresh token travels in the body) and no 401-refresh
    /// recursion. A thrown error here is a transport failure (URLError,
    /// pin-cancel) and propagates unchanged — a TRANSIENT signal. It has
    /// `RenewalLimit.seconds` in all, and past that `RenewalLimit.timedOut` is
    /// thrown, a URLError like any other.
    private func rawRefreshRequest(body: Data) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: "/auth/refresh", relativeTo: baseURL),
              url.scheme?.lowercased() == "https" else {
            throw APIError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let renewal = request
        let session = self.session
        let (data, response) = try await RenewalLimit.within(RenewalLimit.seconds, ask: {
            try await session.data(for: renewal)
        })
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        return (data, http)
    }

    /// The next request goes out on a new connection. The one an answer was
    /// lost on may have been the tunnel's, or of a network the phone has left.
    /// Apple's page of `URLSession.flush(completionHandler:)`: it "ensures that
    /// future requests occur on a new TCP connection". Nobody waits for it.
    private func startOnANewConnection() {
        session.flush(completionHandler: {})
    }

    // MARK: - Device Identity

    /// SSOT device identity, PERSISTED IN THE KEYCHAIN so it is stable for the
    /// life of this install, across sign-outs and app updates. The stored value
    /// is load-bearing: it keys the server-side trusted-device 2FA skip and
    /// connection-slot reclamation. It is PER INSTALL (MR-1726, as on Android):
    /// keychain items outlive the app, so `InstallIdentity.checkOnLaunch`
    /// replaces a previous install's value on a fresh install's first launch,
    /// and a reinstall registers as a new device. Cached after the first
    /// resolution.
    ///
    /// The id is RANDOM, not derived. It used to be
    /// `"ios_" + first32hex(SHA-256(IDFV + "|birdo-vpn-device-ssot-v1"))`, whose
    /// doc comment described Android as doing the same with SSAID — but Android
    /// moved to a random v4 UUID (`DeviceInfoProvider.mintDeviceId`) and this
    /// side was left behind, so the comment documented behaviour that no longer
    /// existed on either platform. A derived id is recomputable by anyone who
    /// learns the IDFV, since the salt is a constant in a PUBLIC repository, and
    /// it cannot be rotated away from because the seed does not change.
    ///
    /// Reading the stored value back UNCHANGED is the migration hinge: an
    /// install that already minted the derived id keeps it, so no existing user
    /// burns a device slot or loses their trusted-device 2FA skip on upgrade.
    /// Only a fresh mint gets the random form.
    private func deviceContext() async -> DeviceIdentity {
        if let cached = cachedDeviceContext { return cached }
        let osVersion = await MainActor.run { PlatformDevice.systemVersion }
        let deviceId: String
        var persisted = true
        if let stored = keychain.deviceId {
            deviceId = stored
        } else {
            // Reuse this process's earlier mint before making a new one. The old
            // id was DERIVED, so an unpersisted mint was harmless -- the next
            // call recomputed the same value. A random mint has no such safety:
            // without this, every failed keychain write would hand the backend a
            // BRAND NEW device, burning a connection slot from the plan's cap
            // and losing the trusted-device 2FA skip each time.
            //
            // The window is real, not theoretical: items are written
            // `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so a write
            // before the first unlock after a reboot fails -- and a boot-time
            // VPN auto-connect is exactly when this runs.
            let minted = pendingDeviceId ?? Self.mintDeviceId()
            pendingDeviceId = minted
            // Re-check before persisting: a concurrent first-call may already
            // have minted, and two random mints would diverge.
            if let raced = keychain.deviceId {
                deviceId = raced
            } else {
                persisted = keychain.saveDeviceId(minted)
                deviceId = minted
            }
        }
        let context = DeviceIdentity(id: deviceId, name: Self.deviceModelName(), osVersion: osVersion)
        // Cache only a DURABLE identity. If the keychain write failed, leaving
        // the cache empty means the next call retries the write (reusing
        // pendingDeviceId, so the id itself stays stable for this process)
        // instead of settling for an id that dies with the process.
        if persisted {
            cachedDeviceContext = context
        }
        return context
    }

    /// Mint a fresh random device id — one format, shared with the fresh-install
    /// reset (`InstallIdentity.mintDeviceId`, MR-1726).
    private static func mintDeviceId() -> String {
        InstallIdentity.mintDeviceId()
    }

    /// PRIVACY: throw this install's device identity away and mint a new one.
    ///
    /// Called on successful account deletion (GDPR Art. 17) by
    /// `AuthViewModel.finishConfirmedDeletion`, so the identity dies with the
    /// account it identified, and the next account registered on this handset
    /// cannot be joined to the erased one. Android has done this since
    /// the SSAID work (`BirdoRepository` calls `resetDeviceIdentity()` in the
    /// deletion path); iOS had no equivalent, so an erased account's device
    /// fingerprint outlived the erasure.
    ///
    /// Deliberately NOT called anywhere a live account still exists: the
    /// backend's `(userId, deviceId)` SSOT and its connect-time slot
    /// reclamation both key on this value, so rotating under a live account
    /// strands the old device row against the plan's device cap.
    func resetDeviceIdentity() {
        let fresh = Self.mintDeviceId()
        keychain.saveDeviceId(fresh)
        // Drop any unpersisted mint too, or a failed write during rotation would
        // resurrect the ERASED account's id on the next deviceContext() call.
        pendingDeviceId = nil
        // The cache holds the OLD id; leaving it would keep sending the erased
        // identity for the rest of the process lifetime.
        cachedDeviceContext = nil
    }

    /// Hardware model identifier, e.g. "Apple iPhone15,3" (Android parity is
    /// "Samsung SM-S926B" style). Fallback `iOS device`.
    private static func deviceModelName() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { rawBuffer in
            String(decoding: rawBuffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return machine.isEmpty ? "iOS device" : "Apple \(machine)"
    }

    // MARK: - Core HTTP

    private func get(path: String) async throws -> Data {
        try await performRequest(method: "GET", path: path, body: nil, authenticated: true)
    }

    private func post(path: String, body: Data?, authenticated: Bool,
                      refusal: ((Int, Data) -> Error?)? = nil) async throws -> Data {
        try await performRequest(method: "POST", path: path, body: body, authenticated: authenticated,
                                 refusal: refusal)
    }

    private func performRequest(
        method: String,
        path: String,
        body: Data?,
        authenticated: Bool,
        contentType: String = "application/json",
        refreshOn401: Bool = true,
        structuredErrors: Bool = false,
        refusal: ((Int, Data) -> Error?)? = nil
    ) async throws -> Data {
        try await performRequestAnswer(method: method, path: path, body: body, authenticated: authenticated,
                                       contentType: contentType, refreshOn401: refreshOn401,
                                       structuredErrors: structuredErrors, refusal: refusal).data
    }

    /// `performRequest` with the final 2xx status too. MR-179: account
    /// deletion tells a 202 hold from a 200 erasure by it.
    private func performRequestAnswer(
        method: String,
        path: String,
        body: Data?,
        authenticated: Bool,
        contentType: String = "application/json",
        /// Set false for endpoints where 401 is a BUSINESS refusal rather than an
        /// expired access token (e.g. GDPR erasure's password re-confirmation).
        /// Refresh-and-retry there wastes a token rotation and replaces the
        /// backend's own explanation with a bogus "Session expired".
        refreshOn401: Bool = true,
        /// With `refreshOn401`: renew for the JWT guard's own 401 only
        /// (`DeletionWire.isGuardRefusal`). Any other 401 is the endpoint's
        /// answer, and the same request again would be refused, and counted, again.
        onlyOnTheGuards401: Bool = false,
        /// Opt IN to `APIError.serverRefusal`, which carries the backend's
        /// `details.code`/`details.reason` alongside the message.
        ///
        /// Deliberately OPT-IN rather than the default. Six existing call sites
        /// pattern-match `case .serverMessage` (all of them in AuthViewModel's
        /// credential-rejection classification), and silently re-typing every
        /// error that happens to carry a `details` block would make those
        /// branches stop matching without a single compiler complaint. Only the
        /// Apple store rail — which is the reason `details.code` exists — asks
        /// for the structured form.
        structuredErrors: Bool = false,
        /// Endpoint-specific refusals classified from the raw status + body
        /// BEFORE the generic mapping discards the body. A non-nil result is
        /// thrown as-is. Only account deletion passes one (owner item 85: its
        /// `two_factor_required` / `two_factor_invalid` codes).
        refusal: ((Int, Data) -> Error?)? = nil,
        /// As `refusal` (checked after it), with the answer's `Retry-After`
        /// header too: MR-2627's deletion nonce shows a 429's wait.
        refusalWithRetryAfter: ((Int, Data, String?) -> Error?)? = nil,
        /// A request of a deletion or of a hold: the session it was begun in.
        /// It then goes out with that session's sign-in, first time and again,
        /// or `DeletionSessionOver` is thrown in its place. Nil for any other.
        begunIn: DeletionSession? = nil
    ) async throws -> (data: Data, status: Int) {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw APIError.invalidURL
        }
        // SEC: refuse to ever issue a non-HTTPS request, even if a future
        // override slips an http:// base URL into config.
        guard url.scheme?.lowercased() == "https" else {
            throw APIError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        if authenticated, let token = try await accessToken(begunIn: begunIn) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        let turnedAway = Self.asksForARenewal(http.statusCode, data, onlyOnTheGuards401: onlyOnTheGuards401)
        try await begunIn?.answered(http.statusCode, turnedAway: turnedAway)

        // A 401 that carries a structured `details.code` is the ENDPOINT'S OWN
        // refusal, never an expired access token, and must not be laundered
        // into a token refresh.
        //
        // WHY THIS EXISTS. `POST /payments/store/apple/link` answers a JWS that
        // Apple's trust anchors reject with `401 { details: { code:
        // "APPLE_JWS_INVALID" } }` (apple-store.service.ts:552). Refreshing on
        // it burned a refresh-token rotation, spent a second of the endpoint's
        // 20/60s bucket re-sending the identical unverifiable JWS, got the
        // identical 401 back and then threw a BARE `.unauthorized` — which
        // DISCARDS `details.code`, so `StoreLinkRefusal.classify(401, nil)`
        // came out `.needsSignIn`: a red "Sign in" banner shown to an
        // already-signed-in user, on every launch and every Restore tap.
        //
        // The test is the CODE, not a blanket `refreshOn401: false` on the call
        // site. A 401 on that endpoint has two sources — the JWT guard (session
        // genuinely expired, no `details.code`, refresh is exactly right) and
        // linkTransaction (Apple's JWS, always coded). Switching refresh off
        // wholesale would fix the coded case by re-breaking the other one: an
        // expired access token would again be reported as "sign in", just less
        // often. Only the guard-issued 401 lacks a code, so only it refreshes.
        let isStructuredRefusal = structuredErrors && Self.structuredCode(in: data) != nil

        // Handle 401 — refresh once, then retry. Concurrent 401s coalesce
        // through `refreshActor` so we never refresh twice in parallel.
        if turnedAway && authenticated && refreshOn401 && !isStructuredRefusal {
            do {
                try await refreshActor.refresh { [weak self] in
                    try await self?.refreshTokens()
                }
            } catch {
                // Rethrow instead of collapsing every failure to "session
                // expired" (finding #1b, spec §0: network errors / 5xx /
                // timeouts KEEP the user logged in). refreshTokens() already
                // maps the DEFINITIVE cases to .unauthorized (no stored token,
                // or /auth/refresh returned 401); everything else (URLError,
                // 403/429/5xx via .httpError, pin-cancel, CancellationError) stays its
                // original TRANSIENT type so logoutIfUnauthorized ignores it and
                // keeps the still-valid 30-day refresh token.
                throw error
            }
            var retry = URLRequest(url: url)
            retry.httpMethod = method
            retry.setValue(contentType, forHTTPHeaderField: "Content-Type")
            retry.httpBody = body
            if let newToken = try await accessToken(begunIn: begunIn) {
                retry.setValue("Bearer \(newToken)", forHTTPHeaderField: "Authorization")
            }
            let (retryData, retryResponse) = try await session.data(for: retry)
            guard let retryHttp = retryResponse as? HTTPURLResponse else {
                throw APIError.invalidResponse
            }
            let turnedAwayAgain = Self.asksForARenewal(retryHttp.statusCode, retryData,
                                                       onlyOnTheGuards401: onlyOnTheGuards401)
            try await begunIn?.answered(retryHttp.statusCode, turnedAway: turnedAwayAgain)
            guard (200...299).contains(retryHttp.statusCode) else {
                if let refused = refusal?(retryHttp.statusCode, retryData) { throw refused }
                if let refused = refusalWithRetryAfter?(retryHttp.statusCode, retryData,
                                                        retryHttp.value(forHTTPHeaderField: "Retry-After")) {
                    throw refused
                }
                // Same rule on the retry: a coded 401 is the endpoint refusing,
                // not the session dying. Collapsing it to `.unauthorized` here
                // would throw the code away after the refresh succeeded, which
                // is a logged-out user for no reason at all.
                if retryHttp.statusCode == 401,
                   !(structuredErrors && Self.structuredCode(in: retryData) != nil) {
                    throw APIError.unauthorized
                }
                throw Self.error(status: retryHttp.statusCode, body: retryData,
                                 structured: structuredErrors)
            }
            return (retryData, retryHttp.statusCode)
        }

        guard (200...299).contains(http.statusCode) else {
            if let refused = refusal?(http.statusCode, data) { throw refused }
            if let refused = refusalWithRetryAfter?(http.statusCode, data,
                                                    http.value(forHTTPHeaderField: "Retry-After")) {
                throw refused
            }
            throw Self.error(status: http.statusCode, body: data, structured: structuredErrors)
        }
        return (data, http.statusCode)
    }

    /// Whether an answer asks for a renewal of the session: a 401, and where the
    /// endpoint has refusals of its own under that status, the guard's alone.
    private static func asksForARenewal(_ status: Int, _ body: Data, onlyOnTheGuards401: Bool) -> Bool {
        guard status == 401 else { return false }
        return !onlyOnTheGuards401
            || DeletionWire.isGuardRefusal(DeletionHTTPAnswer(status: status, body: body, retryAfter: nil))
    }

    /// The access token stored now. For a request of a deletion or of a hold
    /// the comparison of the session and the reading are one step
    /// (`DeletionSession.accessToken`).
    private func accessToken(begunIn: DeletionSession?) async throws -> String? {
        guard let begunIn else { return keychain.accessToken }
        return try await begunIn.accessToken { keychain.accessToken }
    }

    /// Surface the backend's own refusal text ("Port forwarding requires a
    /// Sovereign subscription", "Device limit reached") instead of a bare status
    /// code. Nest error bodies carry `message` as either a string or an array of
    /// validation strings.
    /// The backend's `details.code`, if this body carries one. Nil for every
    /// body that does not — including the JWT guard's own 401, which is what
    /// makes the presence of a code a reliable "the endpoint decided this"
    /// signal rather than "the session expired".
    private static func structuredCode(in body: Data) -> String? {
        guard let parsed = try? JSONDecoder().decode(APIErrorBody.self, from: body),
              let code = parsed.details?.code, !code.isEmpty else { return nil }
        return code
    }

    private static func error(status: Int, body: Data, structured: Bool = false) -> APIError {
        // 426 Upgrade Required = the backend's minimum-supported-version floor.
        // Surface a fixed, actionable string rather than the raw body (Review #219).
        // The two connect routes never get here with a 426: their `refusal:`
        // hook keeps its `details` (`UpdateRequiredRefusal`, MR-1661).
        if status == 426 {
            return .serverMessage("This app version is no longer supported. Update BirdoVPN to reconnect.",
                                  status: status)
        }
        // Mobile-Client #159: an older backend rejects the live-rebuild request
        // fields with a validation 400 that NAMES them — class-validator's
        // `message` on /vpn/connect ("property rebuild should not exist,
        // property currentKeyId should not exist"), zod's `details.formErrors`
        // on the multi-hop twin ("Unrecognized keys: \"rebuild\",
        // \"currentKeyId\""). Both list the keys in the REQUEST BODY's order,
        // so `RebuildFieldRejection` matches each field by FRAGMENT, in either
        // order, never the whole string — that lets the rebuild caller tell
        // "the server does not know `rebuild`" apart from every other 400
        // without depending on how this client happens to order its body.
        if status == 400 {
            let parsed = try? JSONDecoder().decode(APIErrorBody.self, from: body)
            let rejected = RebuildFieldRejection.rejectedFields(
                status: status, message: parsed?.message?.text, formErrors: parsed?.details?.formErrors)
            if !rejected.isEmpty {
                return .unknownRequestField(fields: rejected,
                                            message: parsed?.message?.text ?? "Bad Request",
                                            status: status)
            }
        }
        if structured {
            let parsed = try? JSONDecoder().decode(APIErrorBody.self, from: body)
            let message = parsed?.message?.text
            // `details` is the ONLY key GlobalExceptionFilter copies from a
            // thrown HttpException onto the wire — it rebuilds every other
            // field, so a top-level `code` never arrives. Read it from there or
            // not at all.
            return .serverRefusal(
                message: (message?.isEmpty == false) ? message! : nil,
                status: status,
                code: parsed?.details?.code,
                reason: parsed?.details?.reason
            )
        }
        if let parsed = try? JSONDecoder().decode(APIErrorBody.self, from: body),
           let message = parsed.message?.text, !message.isEmpty {
            // The status travels WITH the message. Without it, a 401 "Invalid
            // credentials" and a 500 "Internal server error" were indistinguishable
            // to callers, which is how a server outage came to look like a bad
            // password (see AuthViewModel.isCredentialRejection).
            return .serverMessage(message, status: status)
        }
        return .httpError(status)
    }
}

// MARK: - Account deletion's wire (MR-2627)

/// The transport `DeletionSend` sends the deletion over: the same pinned
/// session, keychain and refresh coordinator as every other call.
extension APIClient: DeletionTransport {
    /// Read when each request is built, never kept: the DELETE carries the
    /// access token stored THEN, never a copy from when the nonce was fetched.
    /// `DeletionSend` reads it through the deletion's `DeletionSession`.
    func accessTokenStoredNow() -> String? {
        keychain.accessToken
    }

    func sendDeletionRequest(_ request: URLRequest) async throws -> DeletionHTTPAnswer {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        return DeletionHTTPAnswer(status: http.statusCode, body: data,
                                  retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }

    /// The refresh every other call runs on a 401, coalesced the same way.
    ///
    /// Review of #688, D4 (MR-2679): a renewal the server refused (a dead
    /// refresh token, or none stored: `refreshTokens()`' `.unauthorized`) is
    /// `DeletionStepUpFailure.sessionEnded`, so the dialog says to sign in
    /// again. As `.unauthorized` it read "Incorrect password", also to an
    /// account with no password, and no password was checked.
    func renewSessionForDeletion() async throws {
        do {
            try await refreshActor.refresh { [weak self] in
                try await self?.refreshTokens()
            }
        } catch APIError.unauthorized {
            throw DeletionStepUpFailure.sessionEnded
        }
    }
}

// MARK: - Refresh Coordinator
//
// `RefreshCoordinator` (single flight, and the MR-1771 / MR-2500 waits) lives
// in RefreshAnswer.swift, which the unit-test bundle compiles.

// MARK: - Session Generation

/// Monotonic counter that fences post-logout token writes. `refreshTokens()`
/// reads `current` before and after its network call; `invalidateSession()`
/// (sign-out) bumps it, so a refresh that finishes AFTER logout sees a changed
/// generation and drops its rotated pair instead of resurrecting the wiped
/// session (finding #1).
private actor SessionGeneration {
    private var value: UInt64 = 0

    var current: UInt64 { value }

    func bump() {
        value &+= 1
    }
}

// MARK: - Certificate Pinning

/// SPKI-pinning URLSession delegate.
///
/// SOURCE OF TRUTH: `third_party/cert-pins.json` (vendored from
/// `birdo-shared/cert-pins.json`). This set must equal the `birdo.app` pin set
/// declared there, and so must `di/NetworkModule.kt`,
/// `res/xml/network_security_config.xml` and the desktop client's
/// `src-tauri/src/api/cert_pin.rs`. `scripts/check-cert-pins.sh` enforces that
/// in CI on every PR — the comment above used to claim the copies were "kept in
/// sync" with nothing enforcing it, and they had drifted to 8 pins on desktop
/// against 3 here.
private final class PinningDelegate: NSObject, URLSessionDelegate {
    /// Base64-encoded SHA-256 hashes of the SubjectPublicKeyInfo (SPKI) of
    /// every certificate we accept. We require a match against any cert in
    /// the chain (intermediate or root), giving us CA-migration headroom.
    private static let pins: Set<String> = [
        // Live chain measured 2026-08-22: leaf CN=birdo.app -> WE1 -> GTS Root R4.

        // --- live in the presented chain ---
        // WE1 — Google Trust Services intermediate
        "kIdp6NNEd8wsugYyyIYFsi1ylMCED3hZbSR8ZFsa/A4=",
        // GTS Root R4 — the actual trust anchor api.birdo.app chains to.
        // ADDED 2026-08-22. Until now WE1 was the ONLY pin here that could ever
        // match: the other two are anchors this chain does not present, so if
        // the leaf had moved off WE1, iOS would have lost the API outright with
        // no remote recovery.
        "mEflZT5enoR1FuXLgYYGqnVEoZvmf9c2bVBpiOjYQ0c=",
        // GTS Root R1 (root of the second chain Cloudflare serves, to clients that accept only RSA)
        "hxqRlPTu1bMS/0DITB1SSu0vd4u/8l8TjPgfaAp63Gc=",
        // WR1 (Google Trust Services RSA intermediate, in that same second chain)
        "yDu9og255NN5GEf+Bwa9rTrqFQ0EydZ0r1FCh9TdAW4=",

        // --- dormant: cross-CA insurance, not in today's chain ---
        // GlobalSign ECC Root CA - R4 (alternate Google cross-sign anchor)
        "CLOmM1/OXvSPjw5UOYbAf9GKOxImEp9hhku9W90fHMk=",
        // ISRG Root X1 — Let's Encrypt root. The check runs on the verified
        // chain, so this pin covers every chain that ends at this root, whether
        // or not the server sends it. It does not cover YE1 to YE3 below: their
        // chain can end at ISRG Root X2, which is not pinned.
        "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=",
        // Let's Encrypt R10 (RSA issuing intermediate)
        "K7rZOrXHknnsEhUH8nLL4MZkejquUuIvOIr6tCa0rbo=",
        // Let's Encrypt R11 (RSA issuing intermediate)
        "bdrBhpj38ffhxpubzkINl0rG+UyossdhcBYj+Zx2fcc=",
        // Let's Encrypt E5 (ECDSA issuing intermediate)
        "NYbU7PBwV4y9J67c4guWTki8FJ+uudrXL0a4V4aRcrg=",
        // Let's Encrypt E6 (ECDSA issuing intermediate)
        "0Bbh/jEZSKymTy3kTOhsmlHKBB32EDu1KojrP3YfV9c=",
        // Let's Encrypt YE1 (ECDSA issuing intermediate)
        "brzvtCELCIZUo4sD/qPX0ccRtPsd3DY6RfmxpOU9oB4=",
        // Let's Encrypt YE2 (ECDSA issuing intermediate; it issued Cloudflare's last backup certificate)
        "s/tdAOmUzd8syaTuqfgGvFcn6DzA5Cmb+Vby1ST+U3Y=",
        // Let's Encrypt YE3 (ECDSA issuing intermediate, held in reserve)
        "ppiiCCS+BOR6GjPE+kiHMb6SAR8jox6QDiyibJwqz84=",
        // ISRG Root YE (root of YE1, YE2 and YE3)
        "sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=",
    ]

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Standard CA validation must succeed first.
        var trustError: CFError?
        guard SecTrustEvaluateWithError(trust, &trustError) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        // Then SPKI pinning: at least one cert in the chain must match.
        // SecTrustCopyCertificateChain (iOS 15+) replaces the deprecated
        // SecTrustGetCertificateAtIndex/SecTrustGetCertificateCount pair.
        // If the chain cannot be read we FAIL CLOSED — never fall through to
        // .useCredential, which would silently disable pinning.
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        for cert in chain {
            guard let pubKey = SecCertificateCopyKey(cert),
                  let pubKeyData = SecKeyCopyExternalRepresentation(pubKey, nil) as Data? else {
                continue
            }
            let spkiHeader = Self.spkiHeader(for: pubKey)
            var hashable = spkiHeader
            hashable.append(pubKeyData)
            let hash = Self.sha256(hashable).base64EncodedString()
            if Self.pins.contains(hash) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    /// ASN.1 SubjectPublicKeyInfo header bytes that prefix the raw key data
    /// produced by `SecKeyCopyExternalRepresentation`. We only need the RSA
    /// 2048 + EC P-256 / P-384 prefixes to cover every CA in our pin set.
    private static func spkiHeader(for key: SecKey) -> Data {
        let attrs = SecKeyCopyAttributes(key) as? [CFString: Any] ?? [:]
        let type = (attrs[kSecAttrKeyType] as? String) ?? ""
        let size = (attrs[kSecAttrKeySizeInBits] as? Int) ?? 0
        // Bridge the CFString constants to String up front: inside a `case`
        // pattern `x as String` parses as a cast pattern, not an expression.
        let rsaType = kSecAttrKeyTypeRSA as String
        let ecType = kSecAttrKeyTypeECSECPrimeRandom as String
        switch (type, size) {
        case (rsaType, 2048):
            return Data([
                0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09,
                0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01,
                0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0f, 0x00,
            ])
        case (rsaType, 4096):
            return Data([
                0x30, 0x82, 0x02, 0x22, 0x30, 0x0d, 0x06, 0x09,
                0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01,
                0x01, 0x05, 0x00, 0x03, 0x82, 0x02, 0x0f, 0x00,
            ])
        case (ecType, 256):
            return Data([
                0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86,
                0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a,
                0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03,
                0x42, 0x00,
            ])
        case (ecType, 384):
            return Data([
                0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86,
                0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b,
                0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00,
            ])
        default:
            return Data() // Unknown key type — hash will not match any pin.
        }
    }

    private static func sha256(_ data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }
}

// MARK: - API Models
//
// MR-1949: the credential-bearing models (the token pair, LoginResult,
// UserProfile, every sign-in / refresh / store-link body and response) live in
// AuthWire.swift, and VPNConnectionConfig in ConnectWire.swift, so the test
// bundle can check their redacting descriptions (CredentialRedaction.swift).

enum APIError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case unauthorized
    case httpError(Int)
    /// A refusal the backend explained in its own words — show it verbatim.
    ///
    /// `status` is the HTTP status the message arrived on, or nil when the
    /// message is CLIENT-minted (a 2xx `{success:false}` envelope, or a
    /// locally-authored fallback). It exists because "the server explained
    /// itself" and "the server rejected your credentials" are different facts,
    /// and callers were previously unable to tell them apart: a 401 with a
    /// message body and a 500 with a message body both arrived here as a bare
    /// string. Only classify on this field — never by matching the message text,
    /// which is backend copy and changes without notice.
    case serverMessage(String, status: Int?)
    /// A refusal that also carried the backend's STRUCTURED reason, i.e. the
    /// `details` block GlobalExceptionFilter copies verbatim onto the wire.
    ///
    /// Only endpoints that pass `structuredErrors: true` produce this — today
    /// that is the Apple in-app-purchase rail, whose 409s must be told apart by
    /// CODE and never by message text. `message` is nil when the backend sent
    /// no words of its own; the caller then supplies its own copy.
    case serverRefusal(message: String?, status: Int?, code: String?, reason: String?)
    /// Post-quantum protection is enabled but the ML-KEM keypair could not be
    /// produced. Surfaced rather than silently connecting without PQ.
    case quantumKeyUnavailable
    /// A validation 400 whose body NAMES request fields the backend does not
    /// know (class-validator `forbidNonWhitelisted` on /vpn/connect, zod
    /// `.strict()` on the multi-hop twin). Only minted for the live-rebuild
    /// fields (`RebuildFieldRejection`); every other 400 stays `.serverMessage`.
    /// `message` is the server's own text, rendered verbatim like any refusal.
    case unknownRequestField(fields: [String], message: String, status: Int)

    /// The 400 an OLDER backend returns for the live-rebuild request fields
    /// (Mobile-Client #159). Classified from the validation error's own words,
    /// never from the bare status: a genuine 400 must keep the live tunnel up.
    /// The rebuild caller falls back to the pre-#159 disconnect-first path on
    /// exactly this.
    var isRebuildFieldRejection: Bool {
        if case .unknownRequestField(let fields, _, _) = self {
            return fields.contains(where: { LiveRebuildWire.requestFields.contains($0) })
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid URL"
        case .invalidResponse: return "Invalid server response"
        case .unauthorized: return "Session expired. Please log in again."
        case .httpError(let code): return "Server error (\(code))"
        case .serverMessage(let message, _): return message
        case .serverRefusal(let message, let status, _, _):
            if let message, !message.isEmpty { return message }
            return status.map { "Server error (\($0))" } ?? "Server error"
        case .quantumKeyUnavailable:
            return "Could not prepare quantum-protected encryption. Not connecting, because "
                + "continuing would use weaker encryption. Try again, or turn off Quantum "
                + "Protection in Settings."
        case .unknownRequestField(_, let message, _):
            return message
        }
    }
}

/// Canonical subscription/bandwidth truth from `GET /vpn/stats` (spec §3.4).
/// Every field is defaulted so a shape change can never blank the plan.
/// One browsable location from the public (unauthenticated) list. Carries no
/// per-user data — there is no `accessible` flag here, because access is a
/// property of an ACCOUNT and a signed-out viewer has none.
struct PublicLocation: Identifiable, Decodable, Equatable, Sendable {
    let city: String
    let countryCode: String
    let countryName: String
    /// "ONLINE" | "MAINTENANCE" (the backend lists nothing else publicly).
    let status: String
    /// How many nodes Birdo runs in this city.
    let count: Int

    /// City names are unique in the public list (the backend groups by city).
    var id: String { "\(countryCode)-\(city)" }

    var isOnline: Bool { status.uppercased() == "ONLINE" }

    /// Regional-indicator flag for `countryCode`, falling back to the globe.
    var flag: String { flagEmoji(countryCode) }

    /// Explicit memberwise init: declaring `init(from:)` below suppresses the
    /// synthesized one, and tests/previews need to build these.
    init(city: String, countryCode: String, countryName: String, status: String, count: Int) {
        self.city = city
        self.countryCode = countryCode
        self.countryName = countryName
        self.status = status
        self.count = count
    }

    /// Hand-rolled for the same reason as `ServerInfo`: a missing key degrades
    /// to a safe default instead of throwing and blanking the WHOLE list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        city = try c.decodeIfPresent(String.self, forKey: .city) ?? ""
        countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode) ?? ""
        countryName = try c.decodeIfPresent(String.self, forKey: .countryName) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "ONLINE"
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 1
    }

    private enum CodingKeys: String, CodingKey {
        // `location` (lat/lng, for the web globe) is deliberately not decoded —
        // nothing on iOS plots the public list.
        case city, countryCode, countryName, status, count
    }
}

/// `{ locations: [...], cities: N, nodes: N }` — only `locations` is used.
private struct PublicLocationsEnvelope: Decodable {
    let locations: [PublicLocation]
}

struct VpnStats: Sendable, Equatable {
    /// "RECON" | "OPERATIVE" | "SOVEREIGN" — compare case-insensitively.
    let plan: String
    let status: String
    let activeConnections: Int
    let maxConnections: Int
    /// Wire `null` is coerced to 0 and **0 means unlimited** — the deliberate
    /// Android-parity convention (`hasCap = limitGb > 0`). Never render
    /// "0 GB / month".
    let bandwidthLimitGb: Double
    let bandwidthUsedGb: Double
    let bandwidthPeriodEnd: String?
    let bandwidthLastSyncAt: String?
    /// true = synced < 3 min ago; nil = never synced yet.
    let bandwidthIsFresh: Bool?
    let hasPremiumServers: Bool
    let subscriptionEndsAt: String?
    /// MR-3088: whether the plan ends or renews on that day.
    let renewal: PlanRenewal?
    /// Where the plan was bought — the backend resolver's EntitlementSource
    /// ("WEB", "APPLE_APP_STORE", "GOOGLE_PLAY", "FREE_FLOOR"). NOT sent by
    /// `/vpn/stats` today; read when it is, so the paywall can tell a web or
    /// Google Play subscriber from an App Store one (audit 2026-09-29, A-9).
    let source: String?
    /// Every rail entitling the account right now, when the backend reports them.
    let liveSources: [String]?

    var hasBandwidthCap: Bool { bandwidthLimitGb > 0 }
}

/// Compatibility alias — some call sites name the /vpn/stats model this way.
typealias SubscriptionStatus = VpnStats

extension VpnStats: Decodable {
    private enum CodingKeys: String, CodingKey {
        case plan, status, activeConnections, maxConnections
        case bandwidthLimitGb, bandwidthUsedGb, bandwidthPeriodEnd
        case bandwidthLastSyncAt, bandwidthIsFresh, hasPremiumServers
        case subscriptionEndsAt, source, liveSources
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        plan = try c.decodeIfPresent(String.self, forKey: .plan) ?? "RECON"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        activeConnections = try c.decodeIfPresent(Int.self, forKey: .activeConnections) ?? 0
        maxConnections = try c.decodeIfPresent(Int.self, forKey: .maxConnections) ?? 1
        bandwidthLimitGb = try c.decodeIfPresent(Double.self, forKey: .bandwidthLimitGb) ?? 0
        bandwidthUsedGb = try c.decodeIfPresent(Double.self, forKey: .bandwidthUsedGb) ?? 0
        bandwidthPeriodEnd = try c.decodeIfPresent(String.self, forKey: .bandwidthPeriodEnd)
        bandwidthLastSyncAt = try c.decodeIfPresent(String.self, forKey: .bandwidthLastSyncAt)
        bandwidthIsFresh = try c.decodeIfPresent(Bool.self, forKey: .bandwidthIsFresh)
        hasPremiumServers = try c.decodeIfPresent(Bool.self, forKey: .hasPremiumServers) ?? false
        subscriptionEndsAt = try c.decodeIfPresent(String.self, forKey: .subscriptionEndsAt)
        // `try?`: optional, informational fields must never fail the plan
        // snapshot every gate in the app reads.
        renewal = try? PlanRenewal(from: decoder)
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? nil
        liveSources = (try? c.decodeIfPresent([String].self, forKey: .liveSources)) ?? nil
    }
}

// HeartbeatResult lives in HeartbeatWire.swift (MR-1638): it is the heartbeat
// half of the K5 wire contract and is compiled into BirdoVPNTests, which
// cannot host this file.

/// Nest error envelope. `message` is a string for thrown HttpExceptions and an
/// array of strings for class-validator failures, so decode both.
private struct APIErrorBody: Decodable {
    enum Message: Decodable {
        case single(String)
        case many([String])

        var text: String {
            switch self {
            case .single(let s): return s
            case .many(let list): return list.joined(separator: " ")
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let s = try? container.decode(String.self) {
                self = .single(s)
            } else {
                self = .many(try container.decode([String].self))
            }
        }
    }

    let message: Message?
    /// The single reserved key GlobalExceptionFilter passes through from a
    /// thrown HttpException. Everything else on the thrown object is rebuilt
    /// away before serialisation, so this is the ONLY place a machine-readable
    /// code can arrive.
    struct Details: Decodable {
        let code: String?
        let reason: String?
        /// `ZodValidationPipe` puts `error.flatten()` here: issues with an
        /// empty path — zod's `unrecognized_keys` for a `.strict()` schema —
        /// land in `formErrors`. The multi-hop route's "Validation failed"
        /// message never names the field; this does.
        let formErrors: [String]?
    }

    let details: Details?
}

/// Resolved device identity attached to every auth call. The full six-field
/// payload (deviceId/deviceName/deviceType/platform/platformVersion/appVersion)
/// is flattened into each request body below.
private struct DeviceIdentity: Sendable {
    let id: String
    let name: String
    let osVersion: String
}

// DeleteAccountBody lives in AccountDeletion.swift (owner items 85 / 97) so
// AccountDeletionTests can encode the real struct.

/// The part of the `DELETE /api/v1/gdpr/delete` response the app acts on.
private struct DeleteAccountResult: Decodable {
    let storeSubscriptionsStillBilling: [StoreSubscriptionStillBilling]?
}

/// 404 `pending_change_not_found` on a cancel: the hold is already gone.
private struct PendingChangeGone: Error {}

/// A store subscription the server reports as still billing after an account
/// deletion. Every field optional: the backend field is new, and a missing
/// value must not hide the warning.
struct StoreSubscriptionStillBilling: Decodable, Sendable, Equatable {
    /// "APPLE_APP_STORE" or "GOOGLE_PLAY" (the backend's EntitlementSource).
    let store: String?
    let productId: String?
    /// ISO-8601 end of the current paid period, when known.
    let expiresAt: String?

    var isAppStore: Bool { store?.uppercased() == "APPLE_APP_STORE" }
    var isGooglePlay: Bool { store?.uppercased() == "GOOGLE_PLAY" }
}

/// `GET /api/v1/gdpr/delete/preflight` (backend `DeletionPreflight`, returned
/// as `{ success, storeSubscriptionsStillBilling, webSubscriptionWillBeCancelled }`).
/// Every field optional: an absent value means "nothing to name", never an error.
struct DeletionPreflight: Decodable, Sendable, Equatable {
    let storeSubscriptionsStillBilling: [StoreSubscriptionStillBilling]?
    let webSubscriptionWillBeCancelled: Bool?
    /// MR-179: what this account is asked for before a deletion; nil from a
    /// backend older than birdo-web #766.
    let stepUp: DeletionStepUp?

    /// Store subscriptions that will KEEP BILLING after the deletion.
    var stillBilling: [StoreSubscriptionStillBilling] { storeSubscriptionsStillBilling ?? [] }
    /// A web (Polar) subscription is billing and the deletion will cancel it.
    var webWillBeCancelled: Bool { webSubscriptionWillBeCancelled ?? false }
}

// ConnectBody / MultiHopBody live in ConnectWire.swift: they are the K5 wire
// contract and are compiled into BirdoVPNTests (which cannot host this file).

private struct PortForwardBody: Encodable {
    let internalPort: Int
    let proto: String

    // The API field is `protocol`, which is a Swift keyword — map it to `proto`,
    // matching the decoding side in `PortForwardEntry`.
    private enum CodingKeys: String, CodingKey {
        case internalPort
        case proto = "protocol"
    }
}

/// REBUILD (Mobile-Client #159): a `rebuild: true` connect the server refused
/// before touching anything — 2xx `{ success:false, message, rebuildRefused }`.
/// Nothing was evicted or minted; the caller's live tunnel is exactly as it
/// was. Its own type rather than an `APIError` case on purpose: the code means
/// something to exactly one caller (`VpnViewModel.rebuildLive`), and every
/// exhaustive `APIError` switch in AuthViewModel would otherwise have to name
/// a case that can never reach it. `LocalizedError`, so a caller that only
/// renders `localizedDescription` shows the server's words like any refusal.
struct RebuildRefusedError: Error, LocalizedError {
    /// The wire code, verbatim — `RebuildRefusal.event(forCode:)` reads it.
    let code: String
    /// The server's own text, rendered verbatim like any refusal.
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Apple in-app-purchase wire models

/// The account is paying for the same service on two rails at once. Returned
/// by /link rather than emailed, because an anonymous account has no email —
/// and that is exactly the kind of account this happens to.
struct AppleDuplicateBilling: Decodable, Sendable, Equatable {
    /// "WEB" | "APPLE_APP_STORE" | ... — the OTHER rail, not this one.
    let otherSource: String
    let otherPlan: String
    let otherPeriodEnd: String?
    /// Server-authored, and the only string to show: it already names the
    /// plan, the renewal date and where to cancel.
    let message: String
}

/// `POST /payments/store/apple/link` success body.
struct AppleLinkResult: Decodable, Sendable, Equatable {
    let linked: Bool
    /// Server-decided plan slug. Note the client never sent one.
    let plan: String
    let state: String
    let expiresAt: String?
    let duplicateBilling: AppleDuplicateBilling?

    private enum CodingKeys: String, CodingKey {
        case linked, plan, state, expiresAt, duplicateBilling
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Defaulted like every other model here, so a new server field or a
        // renamed one can never turn a SUCCESSFUL purchase into a decode error
        // — the user has already been charged by the time this body arrives.
        linked = try c.decodeIfPresent(Bool.self, forKey: .linked) ?? true
        plan = try c.decodeIfPresent(String.self, forKey: .plan) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
        duplicateBilling = try c.decodeIfPresent(AppleDuplicateBilling.self, forKey: .duplicateBilling)
    }
}

// MARK: - Anonymous number replacement (MR-1707)

/// `POST /auth/anonymous/rotate-number/{prepare,confirm}` (birdo-web #850).
/// Both answer 401 from TWO places, like account deletion: the JWT guard (an
/// expired access token, bare "Unauthorized") and the handler (a wrong proof,
/// `rotation_proof_invalid`). Each wrong proof counts against the server's 5
/// per 15 minutes, so the generic refresh-and-retry must not run for the
/// handler's 401: `AnonNumberRotationWire.classify401` tells them apart and
/// only the bare one refreshes once and sends once more.
extension APIClient {
    /// Step 1: prove the current number (and the password / 2FA code the
    /// account has); the server holds a new number pending for ten minutes and
    /// returns it ONCE. Changes nothing on the account.
    func rotateNumberPrepare(currentNumber: String,
                             password: String?,
                             twoFactorCode: String?) async throws -> RotatePrepareResponse {
        let body = try encoder.encode(RotatePrepareBody(currentNumber: currentNumber,
                                                        password: password,
                                                        twoFactorCode: twoFactorCode))
        let data = try await sendRotation(path: "/auth/anonymous/rotate-number/prepare",
                                          body: body, step: .prepare)
        return try decoder.decode(RotatePrepareResponse.self, from: data)
    }

    /// Step 2: the whole new number, re-typed. On success the old number is
    /// dead, every other session is signed out, and the answer carries this
    /// session's fresh tokens. The caller stores them with the new number
    /// (`AnonNumberRotationCommit`); nothing is written here.
    func rotateNumberConfirm(newNumber: String) async throws -> TokenPairData {
        let device = await deviceContext()
        let body = try encoder.encode(RotateConfirmBody(newNumber: newNumber,
                                                        deviceId: device.id,
                                                        deviceName: device.name,
                                                        platformVersion: device.osVersion,
                                                        appVersion: kBirdoClientVersion))
        let data = try await sendRotation(path: "/auth/anonymous/rotate-number/confirm",
                                          body: body, step: .confirm)
        let parsed = try decoder.decode(RotateConfirmResponse.self, from: data)
        guard parsed.ok != false, let tokens = parsed.tokens,
              !tokens.accessToken.isEmpty, !tokens.refreshToken.isEmpty else {
            // The swap may have happened: never claim success, never retry blind.
            throw APIError.serverMessage("Unexpected server response (no tokens)", status: nil)
        }
        return TokenPairData(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken)
    }

    private func sendRotation(path: String, body: Data,
                              step: AnonNumberRotationWire.Step) async throws -> Data {
        func send() async throws -> Data {
            try await performRequest(
                method: "POST", path: path, body: body, authenticated: true,
                // The 401 is judged here, by `refusal`, not by the generic path.
                refreshOn401: false,
                refusal: { status, data in
                    AnonNumberRotationWire.classify(status: status, body: data, step: step)
                })
        }
        do {
            return try await send()
        } catch RotationRefusal.sessionExpired {
            try await refreshActor.refresh { [weak self] in
                try await self?.refreshTokens()
            }
            do {
                return try await send()
            } catch RotationRefusal.sessionExpired {
                throw APIError.unauthorized
            }
        }
    }
}
