import XCTest

/// MR-2532 [SIGNOUT-DURING-REFRESH-HOLD], owner decision 2026-11-20 (option a):
/// a sign-out ends its session on the server with the REFRESH token whenever
/// the access token cannot, and it never refreshes (`SignOutRevocation`,
/// RefreshAnswer.swift). Before, it sent the bearer alone: an access token
/// that had expired (an hour after the last request, or during a refresh
/// hold) got a 401, the keychain was wiped, and the session lived on the
/// server until it expired.
///
/// The policy is pinned here; APIClient.swift and AuthViewModel.swift cannot
/// be compiled into this bundle, so their use of it is pinned as source.
/// Android twin: BirdoRepository.endServerSession (BirdoRepositoryTest).
final class SignOutRevocationTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_793_000_000)

    /// A JWT whose payload carries `exp` (the header and signature are not read).
    private func jwt(exp: TimeInterval?) -> String {
        var claims: [String: Any] = ["sub": "user-1"]
        if let exp { claims["exp"] = exp }
        let payload = try! JSONSerialization.data(withJSONObject: claims)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJIUzI1NiJ9.\(payload).sig"
    }

    private func plan(access: String?, refresh: String?) -> SignOutRevocation.Plan {
        SignOutRevocation.plan(for: SignOutTokens(accessToken: access, refreshToken: refresh), now: now)
    }

    func testAUsableAccessTokenGoesFirstAndTheRefreshTokenOnlyOnA401() {
        let live = jwt(exp: now.timeIntervalSince1970 + 600)
        XCTAssertEqual(plan(access: live, refresh: "RT"), .bearerThenRefreshTokenOn401)
        XCTAssertTrue(SignOutRevocation.refreshTokenAfterBearer(status: 401, hasRefreshToken: true))
        for status in [200, 204, 403, 429, 500, 503] {
            XCTAssertFalse(SignOutRevocation.refreshTokenAfterBearer(status: status, hasRefreshToken: true), "\(status)")
        }
        XCTAssertFalse(SignOutRevocation.refreshTokenAfterBearer(status: nil, hasRefreshToken: true),
                       "no answer: nothing more is sent")
        XCTAssertFalse(SignOutRevocation.refreshTokenAfterBearer(status: 401, hasRefreshToken: false))
    }

    /// The case the row is about: the access token has expired (or will on
    /// the way), so the bearer cannot end the session. The refresh token goes
    /// at once; nothing refreshes first.
    func testAnExpiredOrExpiringAccessTokenSendsTheRefreshToken() {
        let expired = jwt(exp: now.timeIntervalSince1970 - 10)
        let expiring = jwt(exp: now.timeIntervalSince1970 + SignOutRevocation.accessTokenSkew - 5)
        XCTAssertEqual(plan(access: expired, refresh: "RT"), .refreshToken)
        XCTAssertEqual(plan(access: expiring, refresh: "RT"), .refreshToken)
        XCTAssertEqual(plan(access: nil, refresh: "RT"), .refreshToken)
    }

    func testAnUnreadableAccessTokenIsNotPresented() {
        for bad in ["", "not-a-jwt", "a.b", "a.%%%.c", jwt(exp: nil)] {
            XCTAssertFalse(SignOutRevocation.accessTokenUsable(bad, now: now), bad)
            XCTAssertEqual(plan(access: bad, refresh: "RT"), .refreshToken, bad)
        }
    }

    func testNothingIsSentWithoutAnyTokenTheServerCouldActOn() {
        XCTAssertEqual(plan(access: nil, refresh: nil), .nothing)
        XCTAssertEqual(plan(access: nil, refresh: ""), .nothing)
        XCTAssertEqual(plan(access: jwt(exp: now.timeIntervalSince1970 - 10), refresh: nil), .nothing)
    }

    /// MR-2532, owner decision 2026-11-24: the sign-out's peer release goes
    /// only with an access token that is still usable; otherwise nothing is
    /// sent (the server's sweep frees the slot). Bounded at 10 s.
    func testThePeerReleaseGoesOnlyWithAUsableAccessToken() {
        XCTAssertTrue(SignOutRevocation.releasesPeer(bearer: jwt(exp: now.timeIntervalSince1970 + 600), now: now))
        XCTAssertFalse(SignOutRevocation.releasesPeer(bearer: jwt(exp: now.timeIntervalSince1970 - 10), now: now))
        XCTAssertFalse(SignOutRevocation.releasesPeer(
            bearer: jwt(exp: now.timeIntervalSince1970 + SignOutRevocation.accessTokenSkew - 5), now: now))
        XCTAssertFalse(SignOutRevocation.releasesPeer(bearer: nil, now: now))
        XCTAssertEqual(SignOutRevocation.peerReleaseTimeout, 10)
    }

    /// The tokens never print (CredentialRedacting, as every credential type).
    func testTheSignOutTokensPrintNoToken() {
        let tokens = SignOutTokens(accessToken: "access-secret-xyz", refreshToken: "refresh-secret-xyz")
        for printed in ["\(tokens)", String(describing: tokens), String(reflecting: tokens)] {
            XCTAssertFalse(printed.contains("access-secret-xyz"), printed)
            XCTAssertFalse(printed.contains("refresh-secret-xyz"), printed)
        }
    }

    /// MR-2613 (D-3): nor does the peer release's bearer, now that it is
    /// handed from `disconnectForSignOut` to `logout(releasing:)`.
    func testTheSignOutReleasePrintsNoToken() {
        let release = SignOutRelease(keyId: "key-1", bearer: "access-secret-xyz")
        for printed in ["\(release)", String(describing: release), String(reflecting: release)] {
            XCTAssertFalse(printed.contains("access-secret-xyz"), printed)
        }
    }

    // MARK: - Source pins (APIClient and AuthViewModel cannot be compiled here)

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/SignOutRevocationTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func slice(_ text: String, from start: String, to end: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start),
              let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("not found: \(start) … \(end)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    /// The sign-out reads BOTH tokens before the wipe and hands them to
    /// APIClient.signOut; the bearer-only `logout(bearerToken:)` is gone.
    func testTheSignOutReadsBothTokensBeforeTheWipe() throws {
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let logout = slice(vm, from: "    func logout(releasing release: SignOutRelease? = nil) {", to: "\n    }\n")
        let read = try XCTUnwrap(logout.range(of:
            "SignOutTokens(accessToken: keychain.accessToken, refreshToken: keychain.refreshToken)"))
        let send = try XCTUnwrap(logout.range(of: "await api.signOut(tokens)"))
        let wipe = try XCTUnwrap(logout.range(of: "completeLocalLogout()"))
        XCTAssertLessThan(read.lowerBound, wipe.lowerBound)
        XCTAssertLessThan(send.lowerBound, wipe.lowerBound)
        let api = try source("iosApp/Services/APIClient.swift")
        XCTAssertFalse(api.contains("logout(bearerToken:"))
        XCTAssertFalse(vm.contains("logout(bearerToken:"))
    }

    /// APIClient.signOut carries out the plan and never refreshes.
    func testTheServerHalfNeverRefreshes() throws {
        let api = try source("iosApp/Services/APIClient.swift")
        let signOut = slice(api, from: "func signOut(_ tokens: SignOutTokens) async {", to: "\n    }\n")
        let post = slice(api, from: "private func postLogout(bearer: String?, refreshToken: String?) async -> Int? {",
                         to: "\n    }\n")
        for body in [signOut, post] {
            for forbidden in ["refreshTokens(", "refreshActor", "/auth/refresh", "keychain."] {
                XCTAssertFalse(body.contains(forbidden), forbidden)
            }
        }
        XCTAssertTrue(signOut.contains("SignOutRevocation.plan(for: tokens, now: Date())"))
        XCTAssertTrue(signOut.contains("SignOutRevocation.refreshTokenAfterBearer(status: status,"))
        XCTAssertTrue(post.contains("\"/auth/logout\""))
        XCTAssertTrue(post.contains("request.httpBody = try? encoder.encode(RefreshBody(refresh_token: refreshToken))"))
    }

    /// A refresh on the wire when the sign-out lands has consumed the token the
    /// sign-out reads. The rotation it then gets is never stored, and the
    /// session it renewed is revoked with the token it was handed, but only
    /// while no session is stored (review of #666, L3/L4). Since #671
    /// (MR-2580) the keychain's session vault decides that under its lock,
    /// with the write (`saveRotation`), never an early return on a generation
    /// change: `.replaced` (a sign-in since) is never revoked, `.ended`
    /// (signed out) is revoked bearer-free, and `.signedOut` (nothing durable
    /// could fence the spent token) revokes the dropped pair with its own
    /// refresh token, bearer-free too (#666 review I1, MR-2683). The vault's
    /// decisions are SessionTokenVaultTests'.
    func testTheRefreshFenceRevokesALateRotation() throws {
        let api = try source("iosApp/Services/APIClient.swift")
        let refresh = slice(api, from: "private func refreshTokens() async throws {", to: "\n    }\n")
        // P1, P2: one locked check-and-write, told whether the generation moved.
        let save = slice(refresh, from: "switch keychain.saveRotation(", to: "case .stored, .keptInMemory:")
        XCTAssertTrue(save.contains("expectingRefreshToken: refresh,"))
        XCTAssertTrue(save.contains("sessionEnded: generationNow != generationAtStart"))
        XCTAssertFalse(refresh.contains("guard generationNow == generationAtStart"),
                       "a generation change returns before the locked decision")
        let replaced = slice(refresh, from: "case .replaced:", to: "case .ended:")
        let ended = slice(refresh, from: "case .ended:", to: "case .signedOut:")
        let signedOut = slice(refresh, from: "case .signedOut:", to: "throw APIError.unauthorized")
        // P2: a session other than the renewed one is stored: never revoked.
        XCTAssertFalse(replaced.contains("signOut(") || replaced.contains("logout("),
                       "a rotation over a stored session is revoked")
        // P3: signed out: revoked with the rotation's own refresh token, bearer-free.
        XCTAssertTrue(ended.contains(
            "await self?.signOut(SignOutTokens(accessToken: nil, refreshToken: tokens.refreshToken ?? refresh))"))
        // P4: the dropped pair's OWN refresh token, never the stored ones, and
        // never its bearer (#666 review I1, MR-2683): the refresh token never
        // ends a later sign-in (web #960).
        XCTAssertTrue(signedOut.contains(
            "await self?.signOut(SignOutTokens(accessToken: nil, refreshToken: tokens.refreshToken ?? refresh))"))
        XCTAssertFalse(signedOut.contains("tokens.accessToken"), "the dropped pair is revoked with its bearer")
        for (name, body) in [("ended", ended), ("signedOut", signedOut)] {
            for forbidden in ["keychain.", "refreshTokens(", "refreshActor", "performRequest("] {
                XCTAssertFalse(body.contains(forbidden), "\(name) reaches \(forbidden)")
            }
        }
        // P7: nothing in the refresh writes a pair but the vault's rotation.
        XCTAssertFalse(refresh.contains("keychain.save("))
    }

    /// MR-2532, owner decision 2026-11-24 ("never refresh at sign-out"), the
    /// WHOLE sign-out with the tunnel up and the access token expired:
    /// `disconnectForSignOut` (the teardown, and the peer release it hands
    /// back) and then `logout(releasing:)` (the release, then the session).
    /// Every request on the way is sent once with what is on file and never
    /// through a refresh, and neither holds the local wipe up (review of
    /// #666, H1 and M3). Before, the release was `api.disconnect(keyId:)`, an
    /// authenticated `performRequest` whose 401 refreshed and retried, awaited
    /// before the wipe.
    ///
    /// MR-2613 (D-3): the release and the server half are ONE detached task,
    /// the release first. As two detached tasks they raced: a bearer sign-out
    /// that won revoked the session the release's DELETE presented, which
    /// then got a 401 and left the slot to the sweep. The release's bound is
    /// a total (`SignOutRevocation.bounded`), not URLSession's idle timeout.
    func testTheWholeSignOutNeverRefreshes() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let release = slice(vm, from: "    func disconnectForSignOut() async -> SignOutRelease? {", to: "\n    }\n")
        XCTAssertFalse(release.contains("api.disconnect(keyId:"), "the release refreshes on a 401")
        XCTAssertTrue(release.contains("return SignOutRelease(keyId: keyId, bearer: api.storedAccessToken)"),
                      "the bearer must be read before the wipe and the release handed to the logout")
        XCTAssertFalse(release.contains("Task.detached"), "the release races the server half again")
        XCTAssertFalse(release.contains("releasePeerForSignOut"), "the release is sent apart from the server half")
        XCTAssertFalse(release.contains("try? await api."), "nothing in the release is awaited")

        let api = try source("iosApp/Services/APIClient.swift")
        let peer = slice(api, from: "func releasePeerForSignOut(keyId: String, bearer: String?) async {", to: "\n    }\n")
        XCTAssertTrue(peer.contains("guard SignOutRevocation.releasesPeer(bearer: bearer, now: Date()), let bearer else { return }"))
        XCTAssertTrue(peer.contains("request.timeoutInterval = SignOutRevocation.peerReleaseTimeout"))
        XCTAssertTrue(peer.contains("await SignOutRevocation.bounded(SignOutRevocation.peerReleaseTimeout) {"),
                      "the release is bounded only by URLSession's idle timeout")
        let signOut = slice(api, from: "func signOut(_ tokens: SignOutTokens) async {", to: "\n    }\n")
        let post = slice(api, from: "private func postLogout(bearer: String?, refreshToken: String?) async -> Int? {",
                         to: "\n    }\n")
        for (name, body) in [("releasePeerForSignOut", peer), ("signOut", signOut), ("postLogout", post)] {
            for refreshing in ["performRequest(", "refreshActor", "refreshTokens(", "/auth/refresh", "keychain."] {
                XCTAssertFalse(body.contains(refreshing), "\(name) reaches \(refreshing)")
            }
        }
        // ...and the sign-out itself sends the release, then hands both
        // tokens, read before the wipe, to that one server half
        // (testTheSignOutReadsBothTokensBeforeTheWipe), in one task.
        let auth = try source("iosApp/ViewModels/AuthViewModel.swift")
        let logout = slice(auth, from: "    func logout(releasing release: SignOutRelease? = nil) {", to: "\n    }\n")
        XCTAssertEqual(logout.components(separatedBy: "Task.detached").count - 1, 1,
                       "one task for the release and the server half")
        let sendRelease = try XCTUnwrap(logout.range(of:
            "await api.releasePeerForSignOut(keyId: release.keyId, bearer: release.bearer)"))
        let endSession = try XCTUnwrap(logout.range(of: "await api.signOut(tokens)"))
        XCTAssertLessThan(sendRelease.lowerBound, endSession.lowerBound, "the server half goes before the release")
        XCTAssertEqual(logout.components(separatedBy: "await api.").count - 1, 2,
                       "the release and one server half in logout()")
    }

    /// MR-2613 (D-2, review of #475 / #666): the sign-out latch. It is set at
    /// the sign-out's first step, before the teardown, so a dial or a
    /// heartbeat still out refreshes nothing; every refresh goes through the
    /// coordinator that holds it (RefreshAnswerTests); and only a sign-in
    /// ends it. APIClient cannot be compiled here.
    func testTheSignOutLatchIsSetFirstAndOnlyASignInEndsIt() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let release = slice(vm, from: "    func disconnectForSignOut() async -> SignOutRelease? {", to: "\n    }\n")
        let latch = try XCTUnwrap(release.range(of: "await api.beginSignOut()"))
        let teardown = try XCTUnwrap(release.range(of: "vpnManager.disconnect()"))
        XCTAssertLessThan(latch.lowerBound, teardown.lowerBound, "the teardown runs before the latch")

        let api = try source("iosApp/Services/APIClient.swift")
        let begin = slice(api, from: "func beginSignOut() async {", to: "\n    }\n")
        XCTAssertTrue(begin.contains("await refreshActor.beginSignOut()"))
        let session = slice(api, from: "func beginSession() async {", to: "\n    }\n")
        XCTAssertTrue(session.contains("await refreshActor.endSignOut()"), "a sign-in leaves the latch set")
        let invalidate = slice(api, from: "func invalidateSession() async {", to: "\n    }\n")
        XCTAssertFalse(invalidate.contains("endSignOut"), "the sign-out's own wipe ends the latch")
        XCTAssertEqual(api.components(separatedBy: "refreshActor.endSignOut()").count - 1, 1)
        // Every refresh is the coordinator's, where the latch is read.
        XCTAssertEqual(api.components(separatedBy: "refreshActor.refresh {").count - 1,
                       api.components(separatedBy: "self?.refreshTokens()").count - 1,
                       "a refresh that does not go through the coordinator")
    }

    /// MR-2613 (D-3): every sign-out that tears down with
    /// `disconnectForSignOut` hands the release it returns to
    /// `logout(releasing:)`. A call site that dropped it would never release
    /// the peer (the slot would wait for the server's sweep).
    func testEverySignOutHandsItsReleaseToTheLogout() throws {
        var sites = 0
        for path in ["iosApp/Views/HomeView.swift", "iosApp/Views/ProfileView.swift",
                     "iosApp/Views/ReplaceNumberSheet.swift"] {
            let view = try source(path)
            let calls = view.components(separatedBy: "await vpnVM.disconnectForSignOut()").count - 1
            let handed = view.components(separatedBy:
                "let release = await vpnVM.disconnectForSignOut()").count - 1
            let logouts = view.components(separatedBy: "authVM.logout(releasing: release)").count - 1
            XCTAssertGreaterThan(calls, 0, path)
            XCTAssertEqual(handed, calls, "\(path): a release is dropped")
            XCTAssertEqual(logouts, calls, "\(path): a logout without its release")
            sites += calls
        }
        XCTAssertEqual(sites, 4, "Home, Profile's confirmation, Profile's one tap, Replace number's sign in again")
    }
}
