import XCTest

/// MR-2627 / IOS-609-APPLE-NONCE-CONTRACT (birdo-web #987): the Sign in with
/// Apple step of an account deletion uses the nonce the SERVER issued, sends
/// it back once, and never makes one on the device.
///
/// The reply, the flow, the single-use state and the DELETE's wire run here
/// for real over stubs (DeletionAppleNonce.swift). APIClient, AuthViewModel
/// and AppleSignInService cannot be compiled into this bundle, so where they
/// call it is pinned by source at the end.
final class DeletionAppleNonceTests: XCTestCase {

    /// A nonce shaped like the server's (43 base64url characters) and its
    /// SHA-256 as lowercase hex, computed outside Swift.
    private let serverNonce = "q3V7nX0bL2pR8sT1uW4yZ6aC9dF5gH7jK0mN3pQ6rS9"
    private let serverNonceHash = "069417f4448deb0060793d0f4202e85434fdd6c3ba7e4d0abd25ee43685c9182"
    private let url = URL(string: "https://api.example.test/api/v1/gdpr/delete")!

    // MARK: - The server's nonce

    func testTheNonceReplyDecodes() throws {
        let reply = #"{"success":true,"nonce":"q3V7nX0bL2pR8sT1uW4yZ6aC9dF5gH7jK0mN3pQ6rS9","expiresInSeconds":300}"#
        let issued = try XCTUnwrap(DeletionAppleNonce.decode(Data(reply.utf8)))
        XCTAssertEqual(issued.nonce, serverNonce)
        XCTAssertEqual(issued.expiresInSeconds, 300)
        // No lifetime named: the server's 300 s.
        XCTAssertEqual(DeletionAppleNonce.decode(Data(#"{"nonce":"abc-DEF_123"}"#.utf8))?.expiresInSeconds, 300)
    }

    /// No usable nonce in the reply is no Apple step, never a nonce made here.
    func testAReplyWithoutAUsableNonceIsNoNonce() {
        let tooLong = String(repeating: "a", count: 257)
        let replies = [
            #"{"success":true}"#,
            #"{"success":true,"nonce":""}"#,
            #"{"success":false,"nonce":"abc"}"#,
            #"{"success":true,"nonce":"has space"}"#,
            #"{"success":true,"nonce":42}"#,
            #"{"success":true,"nonce":"\#(tooLong)"}"#,
            "not json",
            "[]",
        ]
        for reply in replies {
            XCTAssertNil(DeletionAppleNonce.decode(Data(reply.utf8)), "reply #\(replies.firstIndex(of: reply) ?? -1)")
        }
    }

    /// Apple gets the SHA-256 of the raw nonce's UTF-8 bytes, as lowercase hex.
    func testAppleGetsTheLowercaseSha256HexOfTheServerNonce() {
        XCTAssertEqual(DeletionAppleNonce.sha256Hex("abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let issued = DeletionAppleNonce(nonce: serverNonce, expiresInSeconds: 300)
        XCTAssertEqual(issued.appleRequestNonce, serverNonceHash)
        XCTAssertEqual(issued.appleRequestNonce, issued.appleRequestNonce.lowercased())
        XCTAssertEqual(issued.appleRequestNonce.count, 64)
    }

    // MARK: - The Apple step

    private struct Refused: Error, Equatable { let tag: String }

    /// Records what the flow did, in order. Lock-guarded: the flow's closures
    /// are `@Sendable`.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var nonces: [Result<DeletionAppleNonce, Error>]
        private var sheets: [Result<DeletionAppleCredential?, Error>]
        private(set) var events: [String] = []

        init(nonces: [Result<DeletionAppleNonce, Error>], sheets: [Result<DeletionAppleCredential?, Error>]) {
            self.nonces = nonces
            self.sheets = sheets
        }

        func fetch() throws -> DeletionAppleNonce {
            lock.lock(); defer { lock.unlock() }
            events.append("nonce")
            guard !nonces.isEmpty else { throw Refused(tag: "no nonce scripted") }
            return try nonces.removeFirst().get()
        }

        func sheet(_ hashedNonce: String) throws -> DeletionAppleCredential? {
            lock.lock(); defer { lock.unlock() }
            events.append("apple:" + hashedNonce)
            guard !sheets.isEmpty else { throw Refused(tag: "no sheet scripted") }
            return try sheets.removeFirst().get()
        }
    }

    private func runStep(_ s: Script) async throws -> DeletionAppleFlow.Outcome {
        try await DeletionAppleFlow.run(fetchNonce: { try s.fetch() },
                                        presentApple: { hashedNonce in try s.sheet(hashedNonce) })
    }

    private func issued(_ nonce: String) -> DeletionAppleNonce {
        DeletionAppleNonce(nonce: nonce, expiresInSeconds: 300)
    }

    func testTheNonceIsFetchedBeforeTheSheetAndAppleGetsItsHash() async throws {
        let s = Script(nonces: [.success(issued(serverNonce))],
                       sheets: [.success(DeletionAppleCredential(authorizationCode: "code-1", identityToken: "id.token.1"))])
        let outcome = try await runStep(s)
        XCTAssertEqual(s.events, ["nonce", "apple:" + serverNonceHash],
                       "the server's nonce first, then Apple's sheet with its SHA-256")
        XCTAssertEqual(outcome, .proof(DeletionAppleProof(authorizationCode: "code-1", identityToken: "id.token.1",
                                                          nonce: serverNonce)),
                       "the proof must carry the RAW server nonce for appleNonce")
    }

    /// 401, 429, 5xx, an unreadable reply or no network: an error, no sheet,
    /// and never a nonce made on the device instead.
    func testANonceFailureShowsNoSheetAndNeverALocalNonce() async {
        let failures: [Error] = [
            DeletionAppleNonceFailure.signInAgain,
            DeletionAppleNonceFailure.rateLimited(DeletionWait(seconds: 42, message: nil)),
            DeletionAppleNonceFailure.unavailable,
            DeletionAppleNonceFailure.unreadable,
            URLError(.notConnectedToInternet),
        ]
        for failure in failures {
            let s = Script(nonces: [.failure(failure)],
                           sheets: [.success(DeletionAppleCredential(authorizationCode: "code", identityToken: "tok"))])
            do {
                _ = try await runStep(s)
                XCTFail("a failed nonce request reached Apple: \(failure)")
            } catch {
                XCTAssertEqual(String(describing: error), String(describing: failure))
            }
            XCTAssertEqual(s.events, ["nonce"], "Apple's sheet was shown without the server's nonce")
        }
    }

    func testACancelledOrFailedSheetIsNoProof() async throws {
        let cancelled = Script(nonces: [.success(issued(serverNonce))], sheets: [.success(nil)])
        let first = try await runStep(cancelled)
        XCTAssertEqual(first, .cancelled)
        let failed = Script(nonces: [.success(issued(serverNonce))], sheets: [.failure(Refused(tag: "apple"))])
        let second = try await runStep(failed)
        XCTAssertEqual(second, .appleFailed)
        XCTAssertEqual(failed.events, ["nonce", "apple:" + serverNonceHash])
    }

    // MARK: - One proof, one send

    private func proof(_ nonce: String) -> DeletionAppleProof {
        DeletionAppleProof(authorizationCode: "code-" + nonce, identityToken: "token-" + nonce, nonce: nonce)
    }

    func testAProofIsHandedOutOnce() {
        var state = DeletionAppleState()
        XCTAssertTrue(state.needsStep(appleWanted: true))
        XCTAssertFalse(state.needsStep(appleWanted: false))
        state.record(.proof(proof("n1")))
        XCTAssertFalse(state.needsStep(appleWanted: true), "a fresh proof waits for its one send")
        XCTAssertEqual(state.takeForSending(), proof("n1"))
        XCTAssertNil(state.takeForSending(), "a sent nonce was handed out a second time")
        XCTAssertTrue(state.needsStep(appleWanted: true),
                      "the next attempt must fetch a new nonce and ask Apple again")
    }

    /// A cancelled or failed sheet is not offered in a loop: the next tap goes
    /// without it until the server asks for Apple again.
    func testADeclinedStepIsNotOfferedInALoopUntilTheServerAsks() {
        var state = DeletionAppleState()
        state.record(.cancelled)
        XCTAssertFalse(state.needsStep(appleWanted: true))
        XCTAssertNil(state.takeForSending())
        XCTAssertFalse(state.needsStep(appleWanted: true))
        state.reset()
        XCTAssertTrue(state.needsStep(appleWanted: true))
        state.record(.appleFailed)
        XCTAssertFalse(state.needsStep(appleWanted: true))
    }

    // MARK: - The DELETE

    /// The deletion's transport: the token stored NOW, scripted answers, and
    /// every request as it was sent.
    private final class Wire: DeletionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?
        private var answers: [DeletionHTTPAnswer]
        private(set) var sent: [URLRequest] = []
        private(set) var renewals = 0
        /// What every renewal throws, if anything (the server refused it).
        private var renewalRefusal: Error?

        init(token: String?, answers: [DeletionHTTPAnswer]) {
            self.token = token
            self.answers = answers
        }

        /// The renewal is refused from now on, with `error`.
        func refuseRenewals(with error: Error) {
            lock.lock(); defer { lock.unlock() }
            renewalRefusal = error
        }

        /// Another call renewed the session: the keychain holds a new token.
        func storeToken(_ value: String?) {
            lock.lock(); defer { lock.unlock() }
            token = value
        }

        func accessTokenStoredNow() -> String? {
            lock.lock(); defer { lock.unlock() }
            return token
        }

        func sendDeletionRequest(_ request: URLRequest) async throws -> DeletionHTTPAnswer {
            try record(request)
        }

        func renewSessionForDeletion() async throws {
            try renewed()
        }

        private func record(_ request: URLRequest) throws -> DeletionHTTPAnswer {
            lock.lock(); defer { lock.unlock() }
            sent.append(request)
            guard !answers.isEmpty else { throw URLError(.timedOut) }
            return answers.removeFirst()
        }

        private func renewed() throws {
            lock.lock(); defer { lock.unlock() }
            renewals += 1
            if let renewalRefusal { throw renewalRefusal }
            token = "access-renewed-\(renewals)"
        }

        /// The JSON body of request `index`.
        func body(_ index: Int) -> [String: String] {
            guard sent.indices.contains(index), let data = sent[index].httpBody,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { return [:] }
            return json
        }

        func bearer(_ index: Int) -> String? {
            sent.indices.contains(index) ? sent[index].value(forHTTPHeaderField: "Authorization") : nil
        }
    }

    private struct Generic: Error, Equatable {
        let status: Int
        let afterRenewal: Bool
    }

    private func answer(_ status: Int, _ json: String = "{}", retryAfter: String? = nil) -> DeletionHTTPAnswer {
        DeletionHTTPAnswer(status: status, body: Data(json.utf8), retryAfter: retryAfter)
    }

    /// Sent in the session it was begun in, which nothing here ends
    /// (DeletionSessionTests ends it).
    private func send(_ body: DeleteAccountBody, over wire: Wire) async throws -> DeletionHTTPAnswer {
        let encoded = try JSONEncoder().encode(body)
        let session = await DeletionSession(epoch: 1, now: { 1 })
        return try await DeletionSend.send(body, encoded: encoded, url: url, in: session, over: wire,
                                           otherError: { answer, afterRenewal -> Error in
                                               Generic(status: answer.status, afterRenewal: afterRenewal)
                                           })
    }

    private var appleBody: DeleteAccountBody {
        DeleteAccountBody(password: nil, appleAuthorizationCode: "code-1",
                          appleIdentityToken: "id.token.1", appleNonce: serverNonce)
    }

    private func deletionBody(_ proof: DeletionAppleProof?) -> DeleteAccountBody {
        DeleteAccountBody(password: nil, appleAuthorizationCode: proof?.authorizationCode,
                          appleIdentityToken: proof?.identityToken, appleNonce: proof?.nonce)
    }

    /// The raw nonce and the token, with the access token stored when the
    /// DELETE is sent. A renewal since the nonce was fetched is fine (the
    /// server binds the nonce to the session ROW), but the DELETE must carry
    /// the CURRENT token, never a copy from when the nonce was fetched.
    func testTheDeleteCarriesTheRawNonceAndTheTokenStoredWhenItIsSent() async throws {
        let wire = Wire(token: "access-at-nonce-time", answers: [answer(200, #"{"success":true}"#)])
        wire.storeToken("access-renewed-meanwhile")
        let result = try await send(appleBody, over: wire)
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertEqual(wire.sent.first?.httpMethod, "DELETE")
        XCTAssertEqual(wire.sent.first?.url, url)
        XCTAssertEqual(wire.bearer(0), "Bearer access-renewed-meanwhile")
        XCTAssertEqual(wire.body(0)["appleNonce"], serverNonce, "the nonce goes back RAW, as issued")
        XCTAssertEqual(wire.body(0)["appleIdentityToken"], "id.token.1")
        XCTAssertNotEqual(wire.body(0)["appleNonce"], serverNonceHash, "the hash went to Birdo instead of Apple")
    }

    /// The JWT guard's 401 (a stale access token, no `details.stepUp`): the
    /// DELETE with the nonce is not renewed and sent again.
    func testA401IsNeverAnsweredByResendingASentNonce() async {
        let wire = Wire(token: "access-1",
                        answers: [answer(401, #"{"statusCode":401,"message":"Unauthorized"}"#), answer(200)])
        do {
            _ = try await send(appleBody, over: wire)
            XCTFail("a 401 was answered by sending the spent nonce again")
        } catch {
            XCTAssertEqual(error as? DeletionStepUpFailure, .sessionExpired)
        }
        XCTAssertEqual(wire.sent.count, 1, "the DELETE with the nonce was sent again")
        XCTAssertEqual(wire.renewals, 0)
    }

    /// The password check's own 401 is the answer, shown as before, and not
    /// followed by a resend either.
    func testThePasswordChecks401IsTheAnswerAndNothingIsResent() async {
        let refusal = #"{"statusCode":401,"error":"Unauthorized","message":"Incorrect password","details":{"stepUp":["apple_reauth"]}}"#
        let wire = Wire(token: "access-1", answers: [answer(401, refusal), answer(200)])
        let body = DeleteAccountBody(password: "wrong", appleAuthorizationCode: "c",
                                     appleIdentityToken: "t", appleNonce: serverNonce)
        do {
            _ = try await send(body, over: wire)
            XCTFail("expected the password refusal")
        } catch {
            XCTAssertEqual(error as? Generic, Generic(status: 401, afterRenewal: false))
        }
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertEqual(wire.renewals, 0)
    }

    func testA403AppleReauthInvalidIsNotResent() async {
        let refusal = #"{"statusCode":403,"error":"apple_reauth_invalid","message":"That Apple sign-in is not for this account.","details":{"stepUp":["apple_reauth"]}}"#
        let wire = Wire(token: "access-1", answers: [answer(403, refusal), answer(200)])
        do {
            _ = try await send(appleBody, over: wire)
            XCTFail("expected apple_reauth_invalid")
        } catch {
            XCTAssertEqual(error as? DeletionRefusal, .appleReauthInvalid)
        }
        XCTAssertEqual(wire.sent.count, 1)
    }

    /// Finding #217 is kept for a deletion without the Apple proof: a stale
    /// token is renewed and the same body sent once more, with the new token.
    func testABodyWithoutTheAppleProofStillRenewsAndResendsOnce() async throws {
        let wire = Wire(token: "access-stale",
                        answers: [answer(401, #"{"statusCode":401,"message":"Unauthorized"}"#), answer(200)])
        let result = try await send(DeleteAccountBody(password: "pw"), over: wire)
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(wire.renewals, 1)
        XCTAssertEqual(wire.sent.count, 2)
        XCTAssertEqual(wire.bearer(0), "Bearer access-stale")
        XCTAssertEqual(wire.bearer(1), "Bearer access-renewed-1", "the resend carries the renewed token")

        let twice = Wire(token: "access-stale", answers: [answer(401), answer(401)])
        do {
            _ = try await send(DeleteAccountBody(password: "pw"), over: twice)
            XCTFail("expected the second 401")
        } catch {
            // Review of #695, L1: the guard again after a renewal is the
            // session ending, never the generic 401 ("Incorrect password").
            XCTAssertEqual(error as? DeletionStepUpFailure, .sessionEnded)
        }
        XCTAssertEqual(twice.sent.count, 2, "one resend, never a loop")
    }

    /// Two attempts, the first refused: each fetches its own nonce and asks
    /// Apple again; the refused attempt's nonce is never sent again.
    func testEveryAttemptFetchesItsOwnNonceAndAsksAppleAgain() async throws {
        let n1 = "nonce-one-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let n2 = "nonce-two-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        let script = Script(
            nonces: [.success(issued(n1)), .success(issued(n2))],
            sheets: [.success(DeletionAppleCredential(authorizationCode: "code-1", identityToken: "token-1")),
                     .success(DeletionAppleCredential(authorizationCode: "code-2", identityToken: "token-2"))])
        let refusal = #"{"statusCode":403,"error":"apple_reauth_invalid","message":"That Apple sign-in is not for this account.","details":{"stepUp":["apple_reauth"]}}"#
        let wire = Wire(token: "access-1", answers: [answer(403, refusal), answer(200, #"{"success":true}"#)])
        var state = DeletionAppleState()

        // Attempt 1, as AuthViewModel.deleteAccount runs it: the step, the proof once, the DELETE.
        XCTAssertTrue(state.needsStep(appleWanted: true))
        let firstStep = try await runStep(script)
        state.record(firstStep)
        let firstProof = state.takeForSending()
        do {
            _ = try await send(deletionBody(firstProof), over: wire)
            XCTFail("expected apple_reauth_invalid")
        } catch {
            XCTAssertEqual(error as? DeletionRefusal, .appleReauthInvalid)
        }

        // Attempt 2: the refused nonce is gone; the step runs again.
        XCTAssertTrue(state.needsStep(appleWanted: true), "the refused attempt's nonce would be sent again")
        if state.needsStep(appleWanted: true) {
            let secondStep = try await runStep(script)
            state.record(secondStep)
        }
        let secondProof = state.takeForSending()
        let result = try await send(deletionBody(secondProof), over: wire)
        XCTAssertEqual(result.status, 200)

        XCTAssertEqual(script.events, ["nonce", "apple:" + DeletionAppleNonce.sha256Hex(n1),
                                       "nonce", "apple:" + DeletionAppleNonce.sha256Hex(n2)])
        XCTAssertEqual(wire.sent.count, 2)
        XCTAssertEqual(wire.body(0)["appleNonce"], n1)
        XCTAssertEqual(wire.body(1)["appleNonce"], n2, "a sent nonce was sent again")
        XCTAssertEqual(wire.body(1)["appleIdentityToken"], "token-2")
    }

    /// A 429 shows the wait (Retry-After, else `details.retryAfter`, else the
    /// server's sentence) and is not retried.
    func testA429ShowsTheWaitAndIsNotRetried() async {
        let locked = #"{"statusCode":429,"error":"too_many_attempts","message":"Too many attempts. Please wait 15 minutes and try again."}"#
        let cases: [(DeletionHTTPAnswer, String)] = [
            (answer(429, locked, retryAfter: "900"), "Try again in 15 minutes"),
            (answer(429, #"{"error":"too_many_attempts","details":{"retryAfter":42}}"#), "Try again in 42 seconds"),
            (answer(429, locked), "Please wait 15 minutes and try again."),
        ]
        for (refusal, wait) in cases {
            let wire = Wire(token: "access-1", answers: [refusal, answer(200)])
            do {
                _ = try await send(appleBody, over: wire)
                XCTFail("a 429 must be shown, not retried")
            } catch {
                let failure = error as? DeletionStepUpFailure
                XCTAssertNotNil(failure, "a 429 fell through to the generic mapping")
                XCTAssertTrue(failure?.userMessage.contains(wait) == true, "the wait is not shown: \(wait)")
                XCTAssertTrue(failure?.userMessage.contains("Nothing was deleted") == true)
            }
            XCTAssertEqual(wire.sent.count, 1, "a 429 was retried")
        }
        XCTAssertEqual(DeletionWait.spoken(1), "1 second")
        XCTAssertEqual(DeletionWait.spoken(59), "59 seconds")
        XCTAssertEqual(DeletionWait.spoken(60), "1 minute")
        XCTAssertEqual(DeletionWait.spoken(61), "2 minutes")
        XCTAssertEqual(DeletionWait.spoken(7200), "2 hours")
    }

    /// A 503 `step_up_unavailable` on the DELETE: nothing was deleted, and the
    /// user is told so.
    func testA503StepUpUnavailableSaysNothingWasDeleted() async {
        let unavailable = #"{"statusCode":503,"error":"step_up_unavailable","message":"We could not check your code just now. Please try again in a minute.","details":{"stepUp":["apple_reauth"]}}"#
        let wire = Wire(token: "access-1", answers: [answer(503, unavailable), answer(200)])
        do {
            _ = try await send(appleBody, over: wire)
            XCTFail("expected step_up_unavailable")
        } catch {
            XCTAssertEqual(error as? DeletionStepUpFailure, .notChecked)
        }
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertTrue(DeletionStepUpFailure.notChecked.userMessage.hasPrefix("Nothing was deleted"))
        // Another 503 stays with the generic mapping.
        XCTAssertNil(DeletionStepUpFailure.classify(answer(503, #"{"statusCode":503,"message":"Service Unavailable"}"#)))
    }

    /// Every failed nonce request is an error on screen that says nothing was
    /// deleted; a 429 says how long to wait.
    func testEveryFailedNonceRequestIsAnErrorOnScreen() {
        func classify(_ status: Int, _ json: String = "{}", retryAfter: String? = nil) -> DeletionAppleNonceFailure? {
            DeletionAppleNonceFailure.classify(status: status, retryAfterHeader: retryAfter, body: Data(json.utf8))
        }
        XCTAssertNil(classify(200, #"{"success":true,"nonce":"abc"}"#))
        XCTAssertEqual(classify(401, #"{"statusCode":401,"error":"idp_auth_invalid","message":"This session cannot confirm changes."}"#),
                       .signInAgain)
        let limited = classify(429, #"{"statusCode":429,"message":"Too many requests. Please try again later."}"#,
                               retryAfter: "42")
        XCTAssertEqual(limited, .rateLimited(DeletionWait(seconds: 42, message: "Too many requests. Please try again later.")))
        XCTAssertTrue(limited?.userMessage.contains("Try again in 42 seconds") == true)
        XCTAssertEqual(classify(503, #"{"statusCode":503,"error":"step_up_unavailable"}"#), .unavailable)
        XCTAssertEqual(classify(500), .unavailable)
        XCTAssertEqual(classify(404), .unavailable)
        let all: [DeletionAppleNonceFailure] = [.signInAgain, .rateLimited(DeletionWait(seconds: nil, message: nil)),
                                                .unavailable, .unreadable]
        for failure in all {
            XCTAssertTrue(failure.userMessage.contains("Nothing was deleted"), "\(failure)")
        }
    }

    // MARK: - Review of #688, M2: the server's nonce only on the identity-token path

    /// Only an account whose factor is `apple_reauth` (the preflight says so,
    /// or the server asked) fetches the server's nonce; every other Apple
    /// account takes the code path, so a failed nonce request cannot block it.
    func testOnlyAnAppleReauthAccountFetchesTheServerNonce() {
        var state = DeletionAppleState()
        XCTAssertFalse(state.usesServerNonce(preflightNeedsAppleReauth: false),
                       "a code-path account (e-mail code, 2FA, password) asks for a nonce")
        XCTAssertTrue(state.usesServerNonce(preflightNeedsAppleReauth: true))
        // The server answered apple_reauth_required / _invalid: the nonce path from then on.
        state.requireIdentityToken()
        state.reset()
        XCTAssertTrue(state.usesServerNonce(preflightNeedsAppleReauth: false))
        XCTAssertTrue(state.needsStep(appleWanted: true))
        // The dialog closed or the user signed out: forgotten.
        state.clear()
        XCTAssertFalse(state.usesServerNonce(preflightNeedsAppleReauth: false))
    }

    /// The code path: Apple's sheet with no nonce request and no nonce, and a
    /// DELETE that carries Apple's code alone, as iOS 1.4.40 sends it.
    func testTheCodePathAsksAppleWithoutANonceAndSendsTheCodeAlone() async throws {
        let outcome = await DeletionAppleFlow.runWithoutNonce(presentApple: { "code-only-1" })
        XCTAssertEqual(outcome, .proof(DeletionAppleProof(authorizationCode: "code-only-1",
                                                          identityToken: nil, nonce: nil)))
        var state = DeletionAppleState()
        state.record(outcome)
        let wire = Wire(token: "access-1", answers: [answer(200, #"{"success":true}"#)])
        _ = try await send(deletionBody(state.takeForSending()), over: wire)
        XCTAssertEqual(wire.body(0), ["appleAuthorizationCode": "code-only-1"],
                       "a code-path request carried a nonce or an identity token")

        let cancelled = await DeletionAppleFlow.runWithoutNonce(presentApple: { nil })
        XCTAssertEqual(cancelled, .cancelled)
        let failed = await DeletionAppleFlow.runWithoutNonce(presentApple: { throw Refused(tag: "apple") })
        XCTAssertEqual(failed, .appleFailed)
    }

    // MARK: - Review of #688, M1: the handler's 401 is a refusal, not an expired session

    /// "Unable to verify identity" (the server's code path, and its last
    /// identity check) comes without `details.stepUp` until the server half of
    /// M1 is deployed, and with it after. Either way it is the handler's
    /// answer: no "tap again", no renewal, and the refused proof is not sent
    /// again, so the user does not loop through Apple sheets until the 429.
    func testTheHandlersUnableToVerifyIdentity401IsARefusalNotAnExpiredSession() async {
        let refusals = [
            #"{"statusCode":401,"message":"Unable to verify identity","error":"Unauthorized"}"#,
            #"{"statusCode":401,"message":"Unable to verify identity","error":"Unauthorized","details":{"stepUp":["email_code"]}}"#,
        ]
        let bodies = [
            appleBody,                                                                 // the identity-token path
            DeleteAccountBody(password: nil, appleAuthorizationCode: "code-only-1"),   // the code path (M2)
        ]
        for refusal in refusals {
            for body in bodies {
                let wire = Wire(token: "access-1", answers: [answer(401, refusal), answer(401, refusal), answer(200)])
                do {
                    _ = try await send(body, over: wire)
                    XCTFail("expected the handler's refusal")
                } catch {
                    XCTAssertEqual(error as? DeletionStepUpFailure, .notConfirmed(byApple: true))
                }
                XCTAssertEqual(wire.sent.count, 1, "the refused proof was sent again")
                XCTAssertEqual(wire.renewals, 0)
            }
        }
        XCTAssertEqual(DeletionStepUpFailure.notConfirmed(byApple: true).userMessage,
                       "Apple could not confirm this Apple ID for this account. Nothing was deleted.")

        // Without Apple's proof the same 401 is still the answer, and the sentence does not name Apple.
        let wire = Wire(token: "access-1", answers: [answer(401, refusals[0]), answer(200)])
        do {
            _ = try await send(DeleteAccountBody(password: nil), over: wire)
            XCTFail("expected the handler's refusal")
        } catch {
            XCTAssertEqual(error as? DeletionStepUpFailure, .notConfirmed(byApple: false))
        }
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertFalse(DeletionStepUpFailure.notConfirmed(byApple: false).userMessage.contains("Apple"))
        XCTAssertTrue(DeletionStepUpFailure.notConfirmed(byApple: false).userMessage.contains("Nothing was deleted"))
    }

    /// The password check's 401 is the answer for a body without the proof
    /// too: shown as before, with no wasted renewal and no resend.
    func testThePasswordChecks401IsNeverResent() async {
        let refusal = #"{"statusCode":401,"error":"Unauthorized","message":"Incorrect password","details":{"stepUp":["password"]}}"#
        let wire = Wire(token: "access-1", answers: [answer(401, refusal), answer(401, refusal)])
        do {
            _ = try await send(DeleteAccountBody(password: "wrong"), over: wire)
            XCTFail("expected the password refusal")
        } catch {
            XCTAssertEqual(error as? Generic, Generic(status: 401, afterRenewal: false))
        }
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertEqual(wire.renewals, 0)
    }

    // MARK: - Review of #688, N1 / N2: the sentences

    /// N2: nothing renewed the session when this is shown.
    func testTheExpiredSessionSentenceClaimsNoRenewal() {
        let text = DeletionStepUpFailure.sessionExpired.userMessage
        XCTAssertFalse(text.contains("renewed"), "nothing has renewed the session yet")
        XCTAssertTrue(text.contains("Nothing was deleted"))
    }

    /// N1: every deletion failure says "Nothing was deleted" where that is
    /// certain (a 4xx or a 503, or a request that never left), and not where
    /// the erasure may have run.
    func testEveryDeletionFailureSaysNothingWasDeletedWhereItIsCertain() {
        for status in [400, 401, 403, 404, 409, 422, 503] {
            XCTAssertTrue(DeletionCopy.failed(status: status).contains("Nothing was deleted"), "\(status)")
        }
        let unknown: [Int?] = [500, 502, 504, nil]
        for status in unknown {
            XCTAssertFalse(DeletionCopy.failed(status: status).contains("Nothing was deleted"), "\(String(describing: status))")
        }
        for sentence in [DeletionCopy.incorrectPassword, DeletionCopy.tooManyAttempts,
                         DeletionCopy.unreachable, DeletionCopy.nothingSent] {
            XCTAssertTrue(sentence.contains("Nothing was deleted"), sentence)
        }
    }

    // MARK: - Review of #688, delta: D1, D2

    /// Apple's no-nonce sheet, scripted: each answer in turn (nil: cancelled).
    private final class CodeSheets: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String?]
        private(set) var shown = 0

        init(_ answers: [String?]) {
            self.answers = answers
        }

        func next() -> String? {
            lock.lock(); defer { lock.unlock() }
            shown += 1
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }

    /// D1: on an account the server does not ask Apple of up front, a
    /// cancelled sheet lets the next tap go without it (owner item 97). When
    /// the server then cannot confirm the account without Apple, the tap after
    /// that runs the sheet again and sends a code, instead of "We could not
    /// confirm that it is you" on every tap until the dialog is reopened.
    func testAfterACancelTheSheetIsOfferedAgainAndACodeIsSent() async throws {
        let unverified = #"{"statusCode":401,"message":"Unable to verify identity","error":"Unauthorized"}"#
        let sheets = CodeSheets([nil, "code-after-cancel"])
        let wire = Wire(token: "access-1", answers: [answer(401, unverified), answer(200, #"{"success":true}"#)])
        var state = DeletionAppleState()

        // Tap 1: the sheet, cancelled. Nothing is sent.
        XCTAssertTrue(state.needsStep(appleWanted: true))
        let first = await DeletionAppleFlow.runWithoutNonce(presentApple: { sheets.next() })
        XCTAssertEqual(first, .cancelled)
        state.record(first, appleRequired: false)

        // Tap 2: without Apple; the server cannot confirm the account.
        XCTAssertFalse(state.needsStep(appleWanted: true))
        do {
            _ = try await send(deletionBody(state.takeForSending()), over: wire)
            XCTFail("expected the handler's refusal")
        } catch let failure as DeletionStepUpFailure {
            XCTAssertEqual(failure, .notConfirmed(byApple: false))
            let offered = state.offerAppleAgain(after: failure)
            XCTAssertTrue(offered, "the sheet is not offered again")
        }

        // Tap 3: the sheet again, and Apple's code goes.
        XCTAssertTrue(state.needsStep(appleWanted: true), "every later tap would send nothing")
        if state.needsStep(appleWanted: true) {
            let again = await DeletionAppleFlow.runWithoutNonce(presentApple: { sheets.next() })
            state.record(again, appleRequired: false)
        }
        let result = try await send(deletionBody(state.takeForSending()), over: wire)
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(sheets.shown, 2, "the sheet was not run again")
        XCTAssertEqual(wire.sent.count, 2)
        XCTAssertEqual(wire.body(0), [:], "tap 2 went without Apple, as before")
        XCTAssertEqual(wire.body(1), ["appleAuthorizationCode": "code-after-cancel"], "no code was sent after the cancel")
    }

    /// D1: on an account the server asks Apple of (`apple_reauth`), a
    /// cancelled or failed sheet does not decline the step: the next tap runs
    /// the sheet again. `offerAppleAgain` acts only after a declined sheet and
    /// only on the handler's refusal of a request with no Apple proof.
    func testACancelOnAnAccountTheServerAsksAppleOfOffersTheSheetOnTheNextTap() {
        var state = DeletionAppleState()
        state.record(.cancelled, appleRequired: true)
        XCTAssertTrue(state.needsStep(appleWanted: true), "the next tap sends no Apple proof to an account that needs one")
        state.record(.appleFailed, appleRequired: true)
        XCTAssertTrue(state.needsStep(appleWanted: true))
        state.record(.proof(proof("n1")), appleRequired: true)
        XCTAssertEqual(state.takeForSending(), proof("n1"))

        var other = DeletionAppleState()
        let nothingDeclined = other.offerAppleAgain(after: .notConfirmed(byApple: false))
        XCTAssertFalse(nothingDeclined, "nothing was declined")
        other.record(.cancelled)
        let withApple = other.offerAppleAgain(after: .notConfirmed(byApple: true))
        XCTAssertFalse(withApple)
        let expired = other.offerAppleAgain(after: .sessionExpired)
        XCTAssertFalse(expired)
        let withoutApple = other.offerAppleAgain(after: .notConfirmed(byApple: false))
        XCTAssertTrue(withoutApple)
        XCTAssertTrue(other.needsStep(appleWanted: true))
    }

    /// D1: the notes no longer promise a deletion without Apple, which has not
    /// been true for Apple-native accounts since #989.
    func testTheAppleNotesAreTrue() {
        for required in [true, false] {
            for note in [DeletionAppleCopy.cancelled(appleRequired: required),
                         DeletionAppleCopy.appleFailed(appleRequired: required)] {
                XCTAssertFalse(note.contains("You can still delete your account"), note)
                XCTAssertTrue(note.contains("Nothing was deleted"), note)
            }
        }
        XCTAssertTrue(DeletionAppleCopy.cancelled(appleRequired: true).contains("sign in with Apple again"))
        XCTAssertTrue(DeletionAppleCopy.cancelled(appleRequired: false).contains("you will be asked again"))
        XCTAssertTrue(DeletionAppleCopy.appleNeeded.contains("Nothing was deleted"))
        XCTAssertTrue(DeletionAppleCopy.appleNeeded.contains("sign in with Apple"))
    }

    /// D2: a nonce route that cannot answer (no #987, or a 5xx) falls back to
    /// the code path only when the preflight said the step-up is not
    /// enforced; never for a 401, a 429 or no network, and never when the
    /// preflight did not load.
    func testANonceOutageFallsBackToTheCodePathOnlyWhenNotEnforced() {
        let outages: [Error] = [DeletionAppleNonceFailure.unavailable, DeletionAppleNonceFailure.unreadable]
        for outage in outages {
            XCTAssertTrue(DeletionAppleFlow.mayFallBackWithoutNonce(after: outage, enforced: false))
            XCTAssertFalse(DeletionAppleFlow.mayFallBackWithoutNonce(after: outage, enforced: true),
                           "enforced: the server needs the identity token")
            XCTAssertFalse(DeletionAppleFlow.mayFallBackWithoutNonce(after: outage, enforced: nil),
                           "no preflight: enforcement is not known")
        }
        let others: [Error] = [DeletionAppleNonceFailure.signInAgain,
                               DeletionAppleNonceFailure.rateLimited(DeletionWait(seconds: 30, message: nil)),
                               URLError(.notConnectedToInternet)]
        for other in others {
            XCTAssertFalse(DeletionAppleFlow.mayFallBackWithoutNonce(after: other, enforced: false), "\(other)")
        }
    }

    // MARK: - Review of #688, D4 (MR-2679): a renewal the server refused

    /// The JWT guard's 401 on a body without the nonce renews the session
    /// (finding #217). When the server refuses that renewal (a dead refresh
    /// token, or none stored), APIClient's transport throws
    /// `DeletionStepUpFailure.sessionEnded`: it is the attempt's answer, and
    /// nothing is sent again.
    func testARefusedRenewalIsTheAnswerAndNothingIsResent() async {
        let guardRefusal = #"{"statusCode":401,"message":"Unauthorized"}"#
        let bodies = [
            DeleteAccountBody(password: nil, appleAuthorizationCode: "code-only-1"),   // the code path (an Apple account)
            DeleteAccountBody(password: nil),                                          // SSO / anonymous
            DeleteAccountBody(password: "pw"),                                         // a password account
        ]
        for body in bodies {
            let wire = Wire(token: "access-stale", answers: [answer(401, guardRefusal), answer(200)])
            wire.refuseRenewals(with: DeletionStepUpFailure.sessionEnded)
            do {
                _ = try await send(body, over: wire)
                XCTFail("a refused renewal was not the answer")
            } catch {
                XCTAssertEqual(error as? DeletionStepUpFailure, .sessionEnded)
            }
            XCTAssertEqual(wire.renewals, 1)
            XCTAssertEqual(wire.sent.count, 1, "the DELETE was sent again after a refused renewal")
        }
    }

    /// D4: a password-less Apple account whose renewal was refused saw
    /// "Incorrect password. Nothing was deleted." No password was checked:
    /// the session has ended, and the way on is to sign in again.
    func testARefusedRenewalSaysSignInAgainNotIncorrectPassword() {
        let text = DeletionStepUpFailure.sessionEnded.userMessage
        XCTAssertTrue(text.contains("Nothing was deleted"), text)
        XCTAssertTrue(text.lowercased().contains("sign in again"), text)
        XCTAssertFalse(text.lowercased().contains("password"), "a password-less account is told its password was wrong")
        XCTAssertNotEqual(text, DeletionCopy.incorrectPassword)
        XCTAssertFalse(text.contains("Apple"), "the renewal is the same for every account")
        // Not a refusal D1 answers by offering Apple's sheet again.
        var state = DeletionAppleState()
        state.record(.cancelled)
        let offered = state.offerAppleAgain(after: .sessionEnded)
        XCTAssertFalse(offered)
    }

    /// Where it is decided (APIClient and AuthViewModel cannot be compiled
    /// into this bundle): the renewal turns the refresh's 401
    /// (`APIError.unauthorized`) into `.sessionEnded`, and the dialog maps a
    /// `DeletionStepUpFailure` before its `.unauthorized` ("Incorrect
    /// password") case.
    func testTheRefusedRenewalIsNamedBeforeTheDialogMapsIt() throws {
        let client = try source("iosApp/Services/APIClient.swift")
        let renew = slice(client, from: "func renewSessionForDeletion() async throws {", to: "\n    }\n")
        XCTAssertTrue(renew.contains("} catch APIError.unauthorized {"),
                      "a refused renewal reaches the dialog as .unauthorized, shown as \"Incorrect password\"")
        XCTAssertTrue(renew.contains("throw DeletionStepUpFailure.sessionEnded"))
        XCTAssertTrue(renew.contains("refreshActor.refresh"), "the renewal no longer goes through the coordinator")
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let map = slice(vm, from: "private static func mapDeleteError(_ error: Error) -> String {", to: "\n    }\n")
        let named = try XCTUnwrap(map.range(of: "if let failure = error as? DeletionStepUpFailure { return failure.userMessage }"))
        let unauthorized = try XCTUnwrap(map.range(of: "case .unauthorized:"))
        XCTAssertLessThan(named.lowerBound, unauthorized.lowerBound)
    }

    /// Review of #695, L1: the renewal returned normally, the renewed session
    /// was then ended on the server, and the JWT guard refused the resend
    /// again. No password was checked: the session has ended. APIClient maps a
    /// 401 after the renewal to `.unauthorized`, shown as "Incorrect password",
    /// so the guard refusal is named here first. The password check's own 401
    /// after a renewal is still the generic answer, shown as before.
    func testAGuardRefusalAfterARenewalThatWorkedIsTheSessionEnding() async {
        let guardRefusal = #"{"statusCode":401,"message":"Unauthorized"}"#
        let passwordRefusal = #"{"statusCode":401,"error":"Unauthorized","message":"Incorrect password","details":{"stepUp":["password"]}}"#
        let bodies = [
            DeleteAccountBody(password: nil, appleAuthorizationCode: "code-only-1"),   // the code path (an Apple account)
            DeleteAccountBody(password: nil),                                          // SSO / anonymous
            DeleteAccountBody(password: "pw"),                                         // a password account
        ]
        for body in bodies {
            let wire = Wire(token: "access-stale", answers: [answer(401, guardRefusal), answer(401, guardRefusal)])
            do {
                _ = try await send(body, over: wire)
                XCTFail("a second guard refusal was not the answer")
            } catch {
                XCTAssertEqual(error as? DeletionStepUpFailure, .sessionEnded,
                               "a session that ended after its renewal is shown as \"Incorrect password\"")
            }
            XCTAssertEqual(wire.renewals, 1)
            XCTAssertEqual(wire.sent.count, 2, "one resend, never a loop")
        }

        let wrong = Wire(token: "access-stale", answers: [answer(401, guardRefusal), answer(401, passwordRefusal)])
        do {
            _ = try await send(DeleteAccountBody(password: "pw"), over: wrong)
            XCTFail("expected the password check's refusal")
        } catch {
            XCTAssertEqual(error as? Generic, Generic(status: 401, afterRenewal: true),
                           "the password check's 401 after a renewal is no longer its own answer")
        }
        XCTAssertEqual(wrong.sent.count, 2)
    }

    /// Review of #695, L2: the 24 h hold (MR-179), asked for mostly by
    /// password-less anonymous accounts that lost their number, rides
    /// APIClient's generic refresh-on-401. A refused renewal there throws
    /// `APIError.unauthorized`, and the dialog read any 401 as "Incorrect
    /// password". The hold request's hook now names the handler's own 401
    /// (the password check, met on the resend after the renewal), so
    /// `.unauthorized` is left for an ended session only. The guard's 401
    /// stays with the generic mapping, which renews the session first.
    func testTheHoldRequestTellsThePasswordCheckFromAnEndedSession() {
        func hook(_ status: Int, _ json: String) -> Error? {
            DeletionHold.holdRequestRefusal(status: status, body: Data(json.utf8))
        }
        let passwordRefusal = #"{"statusCode":401,"error":"Unauthorized","message":"Incorrect password","details":{"stepUp":["password"]}}"#
        XCTAssertEqual(hook(401, passwordRefusal) as? DeletionHoldPasswordRefusal, DeletionHoldPasswordRefusal(),
                       "the hold's password check reaches the dialog as .unauthorized, as an ended session does")
        XCTAssertEqual(hook(401, #"{"statusCode":401,"message":"Password confirmation is required to delete your account"}"#)
                           as? DeletionHoldPasswordRefusal,
                       DeletionHoldPasswordRefusal(), "the handler's sentence without details is its refusal too")
        XCTAssertNil(hook(401, #"{"statusCode":401,"message":"Unauthorized"}"#), "the guard's 401 renews the session")
        XCTAssertNil(hook(401, "{}"), "the guard's 401 renews the session")
        XCTAssertEqual(hook(401, #"{"error":"two_factor_required"}"#) as? DeletionRefusal, .twoFactorRequired,
                       "the 2FA prompt is still asked first")
    }

    /// Where L2 is shown (AuthViewModel cannot be compiled into this bundle):
    /// the hold's password check says "Incorrect password", and a bare
    /// `.unauthorized` (a refused renewal, or the guard again after one)
    /// says the session has ended: in that order, both before the generic catch.
    func testTheHoldRequestSaysSignInAgainForAnEndedSession() throws {
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let hold = slice(vm, from: "func requestDeletionHold(password: String?) {", to: "\n    }\n")
        let password = try XCTUnwrap(hold.range(of: "} catch is DeletionHoldPasswordRefusal {"),
                                     "the hold's password check is not told apart")
        let ended = try XCTUnwrap(hold.range(of: "} catch APIError.unauthorized {"),
                                  "a refused renewal on the hold request says \"Incorrect password\"")
        let generic = try XCTUnwrap(hold.range(of: "} catch {"))
        guard password.lowerBound < generic.lowerBound, ended.lowerBound < generic.lowerBound else {
            return XCTFail("the generic catch reads the 401 first, as \"Incorrect password\"")
        }
        XCTAssertTrue(hold[password.upperBound...].prefix(240).contains("deleteError = \"Incorrect password\""))
        let endedBranch = hold[ended.upperBound..<generic.lowerBound]
        XCTAssertTrue(endedBranch.contains("deleteHoldError = DeletionStepUpFailure.sessionEnded.userMessage"))
        XCTAssertFalse(endedBranch.contains("Incorrect password"))
    }

    // MARK: - The identity token travels with its nonce, or not at all

    func testATokenNeverTravelsWithoutItsNonce() async throws {
        func keys(_ body: DeleteAccountBody) throws -> Set<String> {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any]
            return Set((json ?? [:]).keys)
        }
        XCTAssertEqual(try keys(DeleteAccountBody(password: nil, appleIdentityToken: "id.token", appleNonce: nil)), [])
        XCTAssertEqual(try keys(DeleteAccountBody(password: nil, appleIdentityToken: "id.token", appleNonce: "  ")), [])
        XCTAssertEqual(try keys(DeleteAccountBody(password: nil, appleIdentityToken: nil, appleNonce: serverNonce)), [])
        XCTAssertEqual(try keys(DeleteAccountBody(password: nil, appleIdentityToken: "id.token", appleNonce: serverNonce)),
                       ["appleIdentityToken", "appleNonce"])
        // The authorization code alone still goes: it carries no nonce claim.
        XCTAssertEqual(try keys(DeleteAccountBody(password: nil, appleAuthorizationCode: "code",
                                                  appleIdentityToken: "id.token")),
                       ["appleAuthorizationCode"])

        // On the wire: no request carries a token without its nonce.
        let wire = Wire(token: "access-1", answers: [answer(200)])
        _ = try await send(DeleteAccountBody(password: nil, appleAuthorizationCode: "code", appleIdentityToken: "id.token"),
                           over: wire)
        XCTAssertEqual(wire.sent.count, 1)
        for index in wire.sent.indices {
            let body = wire.body(index)
            XCTAssertFalse(body["appleIdentityToken"] != nil && body["appleNonce"] == nil,
                           "request \(index) carried an identity token without appleNonce")
        }
    }

    // MARK: - Wiring (source pins: these files cannot be compiled into this bundle)

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/DeletionAppleNonceTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Text from `start` up to the next `end`, or "" (failing) when absent.
    private func slice(_ text: String, from start: String, to end: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start),
              let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("not found: \(start) … \(end)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    /// Apple's sheet takes the hash of the server's nonce; nothing on the
    /// deletion path makes a nonce on the device.
    func testTheAppleSheetTakesTheServersNonceNeverALocalOne() throws {
        let service = try source("iosApp/Services/AppleSignInService.swift")
        XCTAssertFalse(service.contains("func proofForAccountDeletion()"), "#609's local-nonce proof is still there")
        let sheet = slice(service, from: "func credentialForAccountDeletion(hashedNonce: String)", to: "\n    }\n")
        XCTAssertTrue(sheet.contains("request.nonce = hashedNonce\n"), "Apple's request does not carry the server nonce's hash")
        XCTAssertFalse(sheet.contains("randomNonce()"), "the deletion makes its own nonce again")
        XCTAssertFalse(sheet.contains("sha256("), "the sheet hashes a second time")
    }

    /// `POST /api/v1/gdpr/delete/apple-nonce`, authenticated, no body, as
    /// `sendDeletionCode`; every failure is a `DeletionAppleNonceFailure`.
    func testTheNonceIsRequestedAsTheContractSays() throws {
        XCTAssertEqual(DeletionAppleNonce.path, "/api/v1/gdpr/delete/apple-nonce")
        let client = try source("iosApp/Services/APIClient.swift")
        let fetch = slice(client, from: "func deletionAppleNonce(begunIn: DeletionSession) async throws -> DeletionAppleNonce {", to: "\n    }\n")
        XCTAssertTrue(fetch.contains("method: \"POST\""))
        XCTAssertTrue(fetch.contains("path: DeletionAppleNonce.path"))
        XCTAssertTrue(fetch.contains("body: nil"))
        XCTAssertTrue(fetch.contains("authenticated: true"))
        XCTAssertTrue(fetch.contains("DeletionAppleNonceFailure.classify("))
        XCTAssertTrue(fetch.contains("DeletionAppleNonce.decode("))
    }

    /// The deletion goes through `DeletionSend` (no resend of a body with the
    /// proof), over a transport that reads the keychain when it sends.
    func testTheDeleteGoesThroughTheSingleSendRule() throws {
        XCTAssertEqual(DeletionSend.path, "/api/v1/gdpr/delete")
        let client = try source("iosApp/Services/APIClient.swift")
        let delete = slice(client, from: "func deleteAccount(password: String?,", to: "\n    }\n")
        XCTAssertTrue(delete.contains("DeletionSend.send("), "the deletion bypasses the single-send rule")
        XCTAssertFalse(delete.contains("refreshOn401: true"), "the deletion is resent after a renewal again")
        XCTAssertFalse(delete.contains("performRequestAnswer("))
        let token = slice(client, from: "func accessTokenStoredNow() -> String? {", to: "\n    }\n")
        XCTAssertTrue(token.contains("keychain.accessToken"), "the DELETE does not read the token stored when it is sent")
    }

    /// The view model fetches the nonce first (through the flow), asks again
    /// after a failed nonce request, and sends each proof once.
    func testTheViewModelFetchesTheNonceFirstAndSendsTheProofOnce() throws {
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let step = slice(vm, from: "private func runAppleReauthStepIfNeeded(in session: DeletionSession) async -> Bool {", to: "\n    }\n")
        XCTAssertTrue(step.contains("DeletionAppleFlow.run("))
        XCTAssertTrue(step.contains("api.deletionAppleNonce(begunIn: session)"))
        XCTAssertTrue(step.contains("credentialForAccountDeletion(hashedNonce:"))
        XCTAssertTrue(step.contains("deletionApple.reset()"), "a failed nonce request is not asked again on the next tap")
        XCTAssertFalse(step.contains("proofForAccountDeletion("))
        let delete = slice(vm, from: "func deleteAccount(password: String?,", to: "\n    }\n")
        XCTAssertTrue(delete.contains("deletionApple.takeForSending()"))
        XCTAssertFalse(vm.contains("private var deletionAppleNonce"), "the nonce is kept for a resend again")
    }

    /// M2 in the view model: the server's nonce only behind the gate; the
    /// code path otherwise; a server's apple_reauth answer switches to the
    /// nonce path; closing the dialog forgets it.
    func testTheViewModelFetchesANonceOnlyForTheIdentityTokenPath() throws {
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let step = slice(vm, from: "private func runAppleReauthStepIfNeeded(in session: DeletionSession) async -> Bool {", to: "\n    }\n")
        let gate = try XCTUnwrap(step.range(of: "if deletionApple.usesServerNonce(preflightNeedsAppleReauth: preflightNeedsAppleReauth) {"))
        let nonce = try XCTUnwrap(step.range(of: "api.deletionAppleNonce(begunIn: session)"))
        let otherwise = try XCTUnwrap(step.range(of: "} else {"))
        let codeOnly = try XCTUnwrap(step.range(of: "apple.authorizationCodeForAccountDeletion()"))
        XCTAssertTrue(gate.lowerBound < nonce.lowerBound && nonce.lowerBound < otherwise.lowerBound
                      && otherwise.lowerBound < codeOnly.lowerBound, "the nonce is fetched outside the gate")
        XCTAssertTrue(step.contains("DeletionAppleFlow.runWithoutNonce("))
        let delete = slice(vm, from: "func deleteAccount(password: String?,", to: "\n    }\n")
        XCTAssertTrue(delete.contains("deletionApple.requireIdentityToken()"))
        XCTAssertTrue(slice(vm, from: "func resetDeletionFlow() {", to: "\n    }\n").contains("deletionApple.clear()"))
    }

    /// L1: the preflight's `two_factor` asks for the code up front, and the
    /// code is checked before the Apple step runs, so Apple's sheet comes
    /// last, once.
    func testTheTwoFactorCodeIsAskedBeforeTheAppleSheet() throws {
        let twoFactor = try JSONDecoder().decode(DeletionStepUp.self,
                                                 from: Data(#"{"factors":["two_factor"],"enforced":false}"#.utf8))
        XCTAssertTrue(twoFactor.needsTwoFactor)
        let alias = try JSONDecoder().decode(DeletionStepUp.self, from: Data(#"{"factors":["apple_reauth"]}"#.utf8))
        XCTAssertFalse(alias.needsTwoFactor)

        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let preflight = slice(vm, from: "func loadDeletionPreflight() {", to: "\n    }\n")
        XCTAssertTrue(preflight.contains("if result?.stepUp?.needsTwoFactor == true { self.deleteRequiresTwoFactor = true }"),
                      "the preflight's two_factor is not asked up front")
        let delete = slice(vm, from: "func deleteAccount(password: String?,", to: "\n    }\n")
        let codeCheck = try XCTUnwrap(delete.range(of: "if deleteRequiresTwoFactor {"))
        let appleStep = try XCTUnwrap(delete.range(of: "await runAppleReauthStepIfNeeded(in: session)"))
        XCTAssertTrue(codeCheck.lowerBound < appleStep.lowerBound)
    }

    /// N1 in the view model: the dialog's sentences come from `DeletionCopy`.
    func testTheDeletionDialogsSentencesComeFromDeletionCopy() throws {
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let map = slice(vm, from: "private static func mapDeleteError(_ error: Error) -> String {", to: "\n    }\n")
        XCTAssertFalse(map.contains("\"Incorrect password\""))
        XCTAssertFalse(map.contains("\"Account deletion failed. Please try again.\""))
        XCTAssertFalse(map.contains("\"Too many attempts. Please wait a moment.\""))
        XCTAssertTrue(map.contains("DeletionCopy.incorrectPassword"))
        XCTAssertTrue(map.contains("DeletionCopy.failed(status:"))
    }

    /// The delta in the view model: D3 (a server's apple_reauth_* answer
    /// brings the sheet), D1 (the notes; the sheet offered again after the
    /// server's refusal), D2 (the fallback only when not enforced).
    func testTheViewModelOffersTheSheetAgainAndFallsBackOnlyWhenNotEnforced() throws {
        let vm = try source("iosApp/ViewModels/AuthViewModel.swift")
        let step = slice(vm, from: "private func runAppleReauthStepIfNeeded(in session: DeletionSession) async -> Bool {", to: "\n    }\n")
        XCTAssertTrue(step.contains("|| deletionApple.identityTokenRequired"),
                      "a server's apple_reauth_* answer does not bring the sheet")
        XCTAssertTrue(step.contains("deletionApple.record(outcome, appleRequired: appleRequired)"))
        XCTAssertTrue(step.contains("DeletionAppleCopy.cancelled(appleRequired: appleRequired)"))
        XCTAssertTrue(step.contains("DeletionAppleCopy.appleFailed(appleRequired: appleRequired)"))
        XCTAssertFalse(step.contains("You can still delete your account"))
        XCTAssertTrue(step.contains("DeletionAppleFlow.mayFallBackWithoutNonce(after: error, enforced: enforced)"))
        let delete = slice(vm, from: "func deleteAccount(password: String?,", to: "\n    }\n")
        XCTAssertTrue(delete.contains("deletionApple.offerAppleAgain(after: failure)"))
        XCTAssertTrue(delete.contains("DeletionAppleCopy.appleNeeded"))
    }

    func testTheTestsRunTheRealFile() throws {
        let yml = try source("project.yml")
        let tests = slice(yml, from: "\n  BirdoVPNTests:", to: "\n  BirdoVPNUITests:")
        XCTAssertTrue(tests.contains("- path: iosApp/Services/DeletionAppleNonce.swift\n"))
    }
}
