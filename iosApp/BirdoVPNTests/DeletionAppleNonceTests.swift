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

        init(token: String?, answers: [DeletionHTTPAnswer]) {
            self.token = token
            self.answers = answers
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
            renewed()
        }

        private func record(_ request: URLRequest) throws -> DeletionHTTPAnswer {
            lock.lock(); defer { lock.unlock() }
            sent.append(request)
            guard !answers.isEmpty else { throw URLError(.timedOut) }
            return answers.removeFirst()
        }

        private func renewed() {
            lock.lock(); defer { lock.unlock() }
            renewals += 1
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

    private func send(_ body: DeleteAccountBody, over wire: Wire) async throws -> DeletionHTTPAnswer {
        let encoded = try JSONEncoder().encode(body)
        return try await DeletionSend.send(body, encoded: encoded, url: url, over: wire,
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
            XCTAssertEqual(error as? Generic, Generic(status: 401, afterRenewal: true))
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

    // MARK: - #989 F3: never a nonce-bearing token without appleNonce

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
        let fetch = slice(client, from: "func deletionAppleNonce() async throws -> DeletionAppleNonce {", to: "\n    }\n")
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
        let step = slice(vm, from: "private func runAppleReauthStepIfNeeded() async -> Bool {", to: "\n    }\n")
        XCTAssertTrue(step.contains("DeletionAppleFlow.run("))
        XCTAssertTrue(step.contains("api.deletionAppleNonce()"))
        XCTAssertTrue(step.contains("credentialForAccountDeletion(hashedNonce:"))
        XCTAssertTrue(step.contains("deletionApple.reset()"), "a failed nonce request is not asked again on the next tap")
        XCTAssertFalse(step.contains("proofForAccountDeletion("))
        let delete = slice(vm, from: "func deleteAccount(password: String?,", to: "\n    }\n")
        XCTAssertTrue(delete.contains("deletionApple.takeForSending()"))
        XCTAssertFalse(vm.contains("private var deletionAppleNonce"), "the nonce is kept for a resend again")
    }

    func testTheTestsRunTheRealFile() throws {
        let yml = try source("project.yml")
        let tests = slice(yml, from: "\n  BirdoVPNTests:", to: "\n  BirdoVPNUITests:")
        XCTAssertTrue(tests.contains("- path: iosApp/Services/DeletionAppleNonce.swift\n"))
    }
}
