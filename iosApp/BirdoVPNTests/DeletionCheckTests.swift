import XCTest

/// After a deletion whose answer was lost: what counts as "the account is
/// gone", and what the app says and does while it does not know.
///
/// "Gone" makes the app forget the account number. A renewal of the sign-in
/// whose answer is lost ends in the same 401 as an erasure, so the two are told
/// apart here: inside the deletion (`DeletionSend`), inside the check
/// (`DeletionCheck`), and at the 401 itself (`DeadRefreshToken`).
///
/// The rules run here for real. APIClient and AuthViewModel cannot be compiled
/// into this bundle, so where they ask is pinned by source at the end.
@MainActor
final class DeletionCheckTests: XCTestCase {

    // MARK: - The check

    /// The phone during the check: scripted answers, and every pause.
    @MainActor
    private final class Phone {
        private var answers: [Result<DeletionCheck.Answer, any Error>]
        private(set) var pauses: [Double] = []
        private(set) var asked = 0
        /// Somebody signs in once this many questions were asked.
        private let signInAfter: Int

        init(_ answers: [Result<DeletionCheck.Answer, any Error>], signInAfter: Int = .max) {
            self.answers = answers
            self.signInAfter = signInAfter
        }

        func check() async -> DeletionCheck.Outcome {
            await DeletionCheck.run(pause: { self.pauses.append($0) },
                                    mayAsk: { self.asked < self.signInAfter },
                                    ask: { try self.next() })
        }

        private func next() throws -> DeletionCheck.Answer {
            asked += 1
            guard !answers.isEmpty else { throw URLError(.timedOut) }
            return try answers.removeFirst().get()
        }
    }

    private typealias Answers = [Result<DeletionCheck.Answer, any Error>]
    private var account: Result<DeletionCheck.Answer, any Error> { .success(.account) }
    private var refused: Result<DeletionCheck.Answer, any Error> { .success(.signInRefused(inDoubt: false)) }
    private var refusedInDoubt: Result<DeletionCheck.Answer, any Error> { .success(.signInRefused(inDoubt: true)) }
    private var lost: Result<DeletionCheck.Answer, any Error> { .failure(URLError(.timedOut)) }

    /// The erasure ended the sign-in, on whichever try the answer gets through.
    func testARefusedSignInIsTheErasure() async {
        let cases: [(answers: Answers, pauses: [Double])] = [
            ([refused], [2]),
            ([lost, refused], [2, 3]),
            ([lost, lost, refused], [2, 3, 3]),
        ]
        for (answers, pauses) in cases {
            let phone = Phone(answers)
            let outcome = await phone.check()
            XCTAssertEqual(outcome, .gone)
            XCTAssertEqual(phone.pauses, pauses)
        }
    }

    /// The same 401 after a renewal whose answer was lost does not say that.
    func testARefusedSignInThatMayBeUsedUpIsNotTheErasure() async {
        let cases: [Answers] = [[refusedInDoubt], [lost, refusedInDoubt], [account, refusedInDoubt]]
        for answers in cases {
            let outcome = await Phone(answers).check()
            XCTAssertEqual(outcome, .signedOutInDoubt, "an account that may be there is taken for gone")
        }
    }

    /// One answer of the account is not enough: the server gives it until the
    /// erasure is through.
    func testTheAccountIsLookedForTwice() async {
        let cases: [(second: Result<DeletionCheck.Answer, any Error>, outcome: DeletionCheck.Outcome)] = [
            (account, .stillExists), (refused, .gone), (lost, .unknown),
        ]
        for (second, expected) in cases {
            let phone = Phone([account, second])
            let outcome = await phone.check()
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(phone.asked, 2)
            XCTAssertEqual(phone.pauses, [2, 6])
        }
    }

    func testThreeTriesWithoutAnAnswerAreUnknown() async {
        let phone = Phone([lost, lost, lost, refused])
        let outcome = await phone.check()
        XCTAssertEqual(outcome, .unknown)
        XCTAssertEqual(phone.asked, 3)
        XCTAssertEqual(phone.pauses, [2, 3, 3])
    }

    /// Asked before every question: a later sign-in's account says nothing here.
    func testNobodyIsAskedOnceSomebodyHasSignedIn() async {
        let cases: [(answers: Answers, signInAfter: Int)] = [([refused], 0), ([lost, refused], 1), ([account, account], 1)]
        for (answers, signInAfter) in cases {
            let phone = Phone(answers, signInAfter: signInAfter)
            let outcome = await phone.check()
            XCTAssertEqual(outcome, .unknown, "\(signInAfter)")
            XCTAssertEqual(phone.asked, signInAfter)
        }
    }

    /// The sign-in as the app keeps it, with the two rules that the real one uses.
    @MainActor
    private final class SignIn {
        private let dead = DeadRefreshToken()
        private var hold = RefreshHoldOff()
        private let token = "refresh-1"
        private(set) var asked = 0

        /// The first question renews the sign-in, and the answer is lost. The
        /// next one presents the used-up token: the 401 of an ended session.
        func ask() throws -> DeletionCheck.Answer {
            asked += 1
            guard asked > 1 else {
                hold.backOff(serverWait: nil, random: 0, now: Date())
                throw URLError(.timedOut)
            }
            dead.record(token, afterAnOpenRenewal: hold.retryOwed)
            hold.reset()
            return .signInRefused(inDoubt: !dead.mayMeanErased(stored: token))
        }
    }

    /// The whole way, with an account that is there all the time.
    func testARenewalThatLosesItsAnswerInsideTheCheckIsNotTheErasure() async {
        let signIn = SignIn()
        let outcome = await DeletionCheck.run(pause: { _ in }, mayAsk: { true }, ask: { try signIn.ask() })
        XCTAssertEqual(outcome, .signedOutInDoubt)
        XCTAssertEqual(signIn.asked, 2)
    }

    // MARK: - Which 401 can be the erasure

    /// The check after one 401. `stored` is the refresh token on file by then,
    /// `before` what the renewals have left in the record.
    private func check(stored: String?, after before: (DeadRefreshToken) -> Void) async -> DeletionCheck.Outcome {
        let dead = DeadRefreshToken()
        before(dead)
        let inDoubt = !dead.mayMeanErased(stored: stored)
        return await DeletionCheck.run(pause: { _ in }, mayAsk: { true }, ask: { .signInRefused(inDoubt: inDoubt) })
    }

    private func refusal(_ code: String) -> Data {
        Data(#"{"statusCode":401,"error":"\#(code)","message":"Unauthorized"}"#.utf8)
    }

    /// The true case: the server refuses the token on file. It names nothing,
    /// or that the account was deleted.
    func testTheRefusalOfTheTokenOnFileIsTheErasure() async {
        for body in [Data(), refusal("UNAUTHORIZED"), refusal("signed_out_account_deleted")] {
            let outcome = await check(stored: "on file") {
                $0.record("on file", namesAnotherReason: SignedOutReason.namesAnotherReason(in: body))
            }
            XCTAssertEqual(outcome, .gone, String(decoding: body, as: UTF8.self))
        }
    }

    /// No token on file: nothing was presented, so the server has refused nothing.
    func testNoTokenOnFileIsNotTheErasure() async {
        let outcome = await check(stored: nil) { _ in }
        XCTAssertEqual(outcome, .signedOutInDoubt)
    }

    /// A renewal that worked, and its pair could not be stored: nothing is on
    /// file. The record can still hold the token of an earlier session.
    func testAPairThatCouldNotBeStoredIsNotTheErasure() async {
        let outcome = await check(stored: nil) { $0.record("an earlier session's") }
        XCTAssertEqual(outcome, .signedOutInDoubt)
    }

    /// The renewal worked, and the question was refused all the same.
    func testA401AfterARenewalThatWorkedIsNotTheErasure() async {
        let forgotten = await check(stored: "renewed") { dead in
            dead.record("on file")
            dead.forget()
        }
        XCTAssertEqual(forgotten, .signedOutInDoubt)
        let another = await check(stored: "renewed") { $0.record("on file") }
        XCTAssertEqual(another, .signedOutInDoubt)
    }

    /// The 401 says why the session ended, and the account is still there. That
    /// holds for a reason this build does not know, and only for that token.
    func testAnotherReasonIsNotTheErasure() async {
        let codes = SignedOutReason.allCases.map(\.rawValue)
            + ["signed_out_removed", "signed_out_account_suspended", "signed_out_by_moon_phase"]
        for code in codes {
            let outcome = await check(stored: "on file") {
                $0.record("on file", namesAnotherReason: SignedOutReason.namesAnotherReason(in: self.refusal(code)))
            }
            XCTAssertEqual(outcome, .signedOutInDoubt, code)
        }
        let again = await check(stored: "on file") { dead in
            dead.record("on file", namesAnotherReason: true)
            dead.record("on file")
        }
        XCTAssertEqual(again, .signedOutInDoubt)
        let next = await check(stored: "on file") { dead in
            dead.record("before", namesAnotherReason: true)
            dead.record("on file")
        }
        XCTAssertEqual(next, .gone)
        for body in [nil, Data(), Data("{}".utf8), Data(#"{"error":401}"#.utf8)] {
            XCTAssertFalse(SignedOutReason.namesAnotherReason(in: body))
        }
    }

    /// `AuthViewModel.sessionEpoch`.
    @MainActor
    private final class Epoch {
        var now: UInt64 = 1
    }

    /// Another call met the 401 first and signed the app out. The deletion's
    /// session knows of it; a later session's 401 is not told to it.
    func testA401ThatAnotherCallHasMetIsKept() {
        let count = Epoch()
        let session = DeletionSession(epoch: 1, now: { count.now })
        XCTAssertFalse(session.signInWasRefused)
        session.signInRefused()
        count.now = 2
        session.signedOut()
        XCTAssertTrue(session.signInWasRefused && session.nobodySignedInSince)

        let earlier = DeletionSession(epoch: 1, now: { count.now })
        earlier.signInRefused()
        XCTAssertFalse(earlier.signInWasRefused)
    }

    /// Where the 401 is recorded, and where a sign-out during a deletion asks.
    func testTheReasonOfThe401IsRecorded() throws {
        let client = try code("iosApp/Services/APIClient.swift")
        let refresh = try member("private func refreshTokens() async throws {", in: client)
        XCTAssertTrue(refresh.contains("deadRefreshToken.record(refresh, afterAnOpenRenewal: afterAnOpenRenewal, "
            + "namesAnotherReason: SignedOutReason.namesAnotherReason(in: data))"), refresh)
        XCTAssertEqual(count("deadRefreshToken.record(", in: client), 1)
        let asks = try member("func mayMeanErased(storedRefreshToken: String?) -> Bool {", in: client)
        XCTAssertTrue(asks.contains("{ deadRefreshToken.mayMeanErased(stored: storedRefreshToken) }"), asks)
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let keeping = try member("private func keepingExpiredNumber(_ signOut: () -> Void) {", in: auth)
        XCTAssertTrue(keeping.contains("if isDeleting, !isNotErased { deletionSession?.signInRefused() } keepingNumber("), keeping)
    }

    // MARK: - The renewal inside the deletion

    /// The deletion's transport: scripted answers, and how the renewal ends.
    private final class Wire: DeletionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Result<DeletionHTTPAnswer, any Error>]
        private let renewal: (any Error)?
        private var requests = 0

        init(_ answers: [Result<DeletionHTTPAnswer, any Error>], renewal: (any Error)? = nil) {
            self.answers = answers
            self.renewal = renewal
        }

        var sent: Int { lock.withLock { requests } }

        func accessTokenStoredNow() -> String? { "token" }

        func sendDeletionRequest(_ request: URLRequest) async throws -> DeletionHTTPAnswer {
            try lock.withLock {
                requests += 1
                guard !answers.isEmpty else { throw URLError(.timedOut) }
                return try answers.removeFirst().get()
            }
        }

        func renewSessionForDeletion() async throws {
            if let renewal { throw renewal }
        }
    }

    private struct Generic: Error {}

    private static func answer(_ status: Int, _ json: String = "{}") -> Result<DeletionHTTPAnswer, any Error> {
        .success(DeletionHTTPAnswer(status: status, body: Data(json.utf8), retryAfter: nil))
    }

    /// The guard's 401: nobody has read the deletion.
    private var turnedAway: Result<DeletionHTTPAnswer, any Error> {
        Self.answer(401, #"{"statusCode":401,"message":"Unauthorized"}"#)
    }

    /// One try, as AuthViewModel makes it. Returns the error it ends with.
    private func attempt(in session: DeletionSession, over wire: Wire) async -> (any Error)? {
        do {
            _ = try await session.answer(isErasure: true) { @MainActor () async throws -> DeletionHTTPAnswer in
                let body = DeleteAccountBody(password: "pw")
                let answer = try await DeletionSend.send(
                    body, encoded: try JSONEncoder().encode(body),
                    url: URL(string: "https://api.example.test/api/v1/gdpr/delete")!,
                    in: session, over: wire, otherError: { @Sendable _, _ -> Error in Generic() })
                if case .deletion = DeletionHold.classifySuccess(status: answer.status, body: answer.body) { return answer }
                throw DeletionHoldRefusal.alreadyPending(nil)
            }
            return nil
        } catch {
            return error
        }
    }

    /// Turned away, and the renewal that follows gets no answer: nothing was
    /// deleted, nothing is checked, and no tunnel is taken down.
    func testARenewalWithoutAnAnswerIsNotALostDeletion() async {
        let codes: [URLError.Code] = [.timedOut, .networkConnectionLost, .badServerResponse, .cannotParseResponse,
                                      .zeroByteResource, .notConnectedToInternet]
        for code in codes {
            let session = DeletionSession(epoch: 1, now: { 1 })
            let wire = Wire([turnedAway, Self.answer(200)], renewal: URLError(code))
            let error = await attempt(in: session, over: wire)
            XCTAssertEqual(error as? DeletionStepUpFailure, .renewalUnanswered, "\(code)")
            if let error {
                XCTAssertEqual(AccountDeletion.route(error), .failed, "\(code): taken for a lost deletion")
            }
            XCTAssertEqual(wire.sent, 1, "\(code)")
            XCTAssertFalse(session.mayBeErased, "\(code)")
        }
        XCTAssertEqual(DeletionStepUpFailure.renewalUnanswered.userMessage, DeletionCopy.unreachable)
    }

    /// The deletion's own answer lost, first time or again, is still checked.
    func testALostDeletionIsStillALostDeletion() async {
        let cases: [[Result<DeletionHTTPAnswer, any Error>]] = [[], [turnedAway]]
        for answers in cases {
            let session = DeletionSession(epoch: 1, now: { 1 })
            let error = await attempt(in: session, over: Wire(answers))
            XCTAssertEqual(error.map(AccountDeletion.route), .outcomeUnknown)
            XCTAssertTrue(session.mayBeErased)
        }
    }

    // MARK: - The next try

    /// The second try finds the sign-in refused. Whether that can be the first
    /// one's work depends on how the first one ended.
    func testARefusedSignInAfterADeletionThatMayHaveGoneThroughIsInDoubt() async {
        let password = #"{"statusCode":401,"message":"Incorrect password","details":{"stepUp":["password"]}}"#
        let firsts: [(name: String, wire: Wire, open: Bool)] = [
            ("lost answer", Wire([.failure(URLError(.timedOut))]), true),
            ("connection lost", Wire([.failure(URLError(.networkConnectionLost))]), true),
            ("500", Wire([Self.answer(500)]), true),
            ("502", Wire([Self.answer(502)]), true),
            ("504", Wire([Self.answer(504)]), true),
            ("sent again, and lost", Wire([turnedAway]), true),
            ("turned away, renewal lost", Wire([turnedAway], renewal: URLError(.timedOut)), false),
            ("offline", Wire([.failure(URLError(.notConnectedToInternet))]), false),
            ("a code was asked for", Wire([Self.answer(403, #"{"error":"two_factor_required"}"#)]), false),
            ("wrong password", Wire([Self.answer(401, password)]), false),
            ("too many tries", Wire([Self.answer(429)]), false),
            ("the server could not check", Wire([Self.answer(503)]), false),
            ("held", Wire([Self.answer(202, #"{"status":"change_pending"}"#)]), false),
        ]
        for (name, wire, open) in firsts {
            let first = DeletionSession(epoch: 1, now: { 1 })
            _ = await attempt(in: first, over: wire)
            let second = DeletionSession(epoch: 1, now: { 1 }, after: first)
            let error = await attempt(in: second, over: Wire([turnedAway], renewal: DeletionStepUpFailure.sessionEnded))
            XCTAssertEqual(error as? DeletionStepUpFailure, .sessionEnded, name)
            XCTAssertEqual(second.mayBeErased, open, name)
            XCTAssertTrue(second.turnedAway, name)
            // A later session's deletion is another one.
            XCTAssertFalse(DeletionSession(epoch: 2, now: { 2 }, after: first).mayBeErased, name)
        }
    }

    /// A hold deletes nothing yet: a lost answer to it leaves no doubt about the account.
    func testALostHoldIsNotALostDeletion() async {
        for isErasure in [false, true] {
            let session = DeletionSession(epoch: 1, now: { 1 })
            do {
                _ = try await session.answer(isErasure: isErasure) { @MainActor () async throws -> Int in
                    _ = try session.accessToken { "token" }
                    throw URLError(.timedOut)
                }
                XCTFail("expected the lost answer")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .timedOut)
            }
            XCTAssertEqual(session.mayBeErased, isErasure)
        }
    }

    /// What settles it: an answer from behind the sign-in check, or the check
    /// that found the account. Not one that can come from in front of it.
    func testOnlyTheAccountItselfSettlesTheDoubt() async {
        let answers: [(status: Int, json: String, settles: Bool)] = [
            (401, #"{"statusCode":401,"message":"Incorrect password"}"#, true),
            (400, "{}", true), (409, "{}", true), (422, "{}", true),
            (403, "{}", false), (429, "{}", false), (503, "{}", false), (500, "{}", false),
        ]
        for (status, json, settles) in answers {
            let first = DeletionSession(epoch: 1, now: { 1 })
            _ = await attempt(in: first, over: Wire([]))
            let second = DeletionSession(epoch: 1, now: { 1 }, after: first)
            _ = await attempt(in: second, over: Wire([Self.answer(status, json)]))
            XCTAssertEqual(second.mayBeErased, !settles, "\(status)")
            XCTAssertFalse(second.turnedAway, "\(status)")
        }
        let session = DeletionSession(epoch: 1, now: { 1 })
        _ = await attempt(in: session, over: Wire([]))
        session.accountStillExists()
        XCTAssertFalse(session.mayBeErased)
    }

    // MARK: - What is said

    /// While the account may be gone, no sentence says that nothing was deleted.
    func testNothingIsDeniedWhileItIsOpen() {
        let wait = DeletionWait(seconds: 60, message: nil)
        let failures: [DeletionStepUpFailure] = [.rateLimited(wait), .notChecked, .sessionExpired, .notConfirmed(byApple: true),
                                                 .notConfirmed(byApple: false), .sessionEnded, .renewalUnanswered]
        let nonce: [DeletionAppleNonceFailure] = [.signInAgain, .rateLimited(wait), .unavailable, .unreadable]
        var claims: [String] = [DeletionCopy.incorrectPassword, DeletionCopy.tooManyAttempts,
                                DeletionCopy.unreachable, DeletionCopy.nothingSent]
        claims += failures.map(\.userMessage)
        claims += nonce.map(\.userMessage)
        for sentence in claims {
            XCTAssertTrue(sentence.contains("Nothing was deleted"), "no claim, so not a case here: \(sentence)")
            XCTAssertEqual(DeletionCopy.said(sentence, mayBeErased: true), DeletionCopy.stillOpen)
            XCTAssertEqual(DeletionCopy.said(sentence, mayBeErased: false), sentence)
        }
        let open = DeletionCopy.failed(status: 500)
        XCTAssertEqual(DeletionCopy.said(open, mayBeErased: true), open)
        for sentence in [DeletionCopy.stillOpen, DeletionCopy.signedOutInDoubt] {
            XCTAssertFalse(sentence.contains("Nothing was deleted"))
        }
    }

    func testTheWords() {
        XCTAssertEqual(DeletionCopy.stillOpen, "The app could not check whether your account was deleted. "
            + "Check your connection and try again; if the account is already gone, the app will sign you out.")
        XCTAssertEqual(DeletionCopy.signedOutInDoubt, "Your session has ended, and the app could not check "
            + "whether your account was deleted. Sign in again to see whether it is still there. "
            + "Apple, Google and GitHub make a new account if the old one is gone.")
    }

    // MARK: - Where the app asks (source pins)

    /// A source file without its comments.
    private func code(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/DeletionCheckTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// The member starting at `signature`, up to its closing brace, on one line.
    private func member(_ signature: String, in text: String, line: UInt = #line) throws -> String {
        let from = try XCTUnwrap(text.range(of: signature), "not found: \(signature)", line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }\n", range: from.upperBound..<text.endIndex),
                               "no end after: \(signature)", line: line)
        return text[from.lowerBound..<to.upperBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func count(_ part: String, in text: String) -> Int {
        text.components(separatedBy: part).count - 1
    }

    /// The check asks for the account, with the doubt of the 401 it met.
    func testTheAppRunsTheCheck() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let probe = try member("private func probeAccountAfterLostDeletionAnswer(in session: DeletionSession)", in: auth)
        XCTAssertTrue(probe.contains("await DeletionCheck.run( pause: { try? await Task.sleep(for: .seconds($0)) }, "
            + "mayAsk: { session.nobodySignedInSince }, "
            + "ask: { do { _ = try await self.api.fetchProfile() return .account } catch APIError.unauthorized { "
            + "let mayMeanErased = session.signInWasRefused "
            + "|| self.api.mayMeanErased(storedRefreshToken: self.keychain.refreshToken) "
            + "return .signInRefused(inDoubt: !mayMeanErased) } } )"), probe)
        let lost = try member("private func resolveUnknownDeletionOutcome(in session: DeletionSession,", in: auth)
        XCTAssertTrue(lost.contains("case .signedOutInDoubt: signOutInDoubt(session) "
            + "case .stillExists: session.accountStillExists() deleteError ="), lost)
    }

    /// The sign-out in doubt keeps the number and forgets neither it nor the device.
    func testASignOutInDoubtKeepsTheNumberAndSaysWhy() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let out = try member("private func signOutInDoubt(_ session: DeletionSession) {", in: auth)
        XCTAssertTrue(out.contains("{ guard session.nobodySignedInSince else { return } "
            + "if session.isCurrent { keepingNumber(if: true) { completeLocalLogout() } } "
            + "if isPresentingSignIn { error = DeletionCopy.signedOutInDoubt } "
            + "else { signedOutNotice = DeletionCopy.signedOutInDoubt } }"), out)
        let asks = try member("private func signsOutInDoubt(_ session: DeletionSession) -> Bool {", in: auth)
        XCTAssertTrue(asks.contains("{ guard session.mayBeErased, session.turnedAway, "
            + "api.mayEndStoredSession(storedRefreshToken: keychain.refreshToken) else { return false } "
            + "signOutInDoubt(session) return true }"), asks)
    }

    /// The deletion, the hold and the Apple step: a refused sign-in in doubt
    /// signs out, and every other sentence goes through `DeletionCopy.said`.
    func testEveryFailureOfATryKnowsTheDoubt() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let delete = try member("func deleteAccount(password: String?,", in: auth)
        XCTAssertTrue(delete.contains("} else if (error as? DeletionStepUpFailure) != .sessionEnded || !signsOutInDoubt(session) { "
            + "self.deleteError = DeletionCopy.said(Self.mapDeleteError(error), mayBeErased: session.mayBeErased) }"), delete)
        let hold = try member("func requestDeletionHold(password: String?) {", in: auth)
        XCTAssertTrue(hold.contains("} catch APIError.unauthorized { if signsOutInDoubt(session) { return } "
            + "deleteHoldError = DeletionStepUpFailure.sessionEnded.userMessage }"), hold)
        XCTAssertTrue(hold.contains("deleteHoldError = DeletionCopy.said(Self.mapHoldError(error), mayBeErased: session.mayBeErased)"), hold)
        let step = try member("private func runAppleReauthStepIfNeeded(in session: DeletionSession) async -> Bool {", in: auth)
        XCTAssertTrue(step.contains("if Self.refusesTheSession(error), signsOutInDoubt(session) { return false } "
            + "deleteError = DeletionCopy.said(Self.mapAppleNonceError(error), mayBeErased: session.mayBeErased) return false"), step)
        let refuses = try member("private static func refusesTheSession(_ error: Error) -> Bool {", in: auth)
        XCTAssertTrue(refuses.contains("if case APIError.unauthorized = error { return true } "
            + "return (error as? DeletionAppleNonceFailure) == .signInAgain"), refuses)
        // The second is the request for the code by e-mail, which is no try.
        XCTAssertEqual(count("Self.mapDeleteError(error)", in: auth), 2, "a sentence of the deletion that does not know the doubt")
        XCTAssertEqual(count("Self.mapHoldError(error)", in: auth), 1)
        XCTAssertEqual(count("Self.mapAppleNonceError(error)", in: auth), 1)
    }

    /// The hold's own 401 is its answer: a wrong password is sent once.
    func testTheHoldIsSentAgainOnlyAfterTheGuards401() throws {
        let client = try code("iosApp/Services/APIClient.swift")
        let hold = try member("func requestDeletionHold(", in: client)
        XCTAssertTrue(hold.contains("refreshOn401: true, onlyOnTheGuards401: true,"), hold)
        let request = try member("private func performRequestAnswer(", in: client)
        XCTAssertTrue(request.contains("let turnedAway = Self.asksForARenewal(http.statusCode, data, "
            + "onlyOnTheGuards401: onlyOnTheGuards401)"), request)
        XCTAssertTrue(request.contains("if turnedAway && authenticated && refreshOn401 && !isStructuredRefusal {"), request)
        XCTAssertTrue(request.contains("let turnedAwayAgain = Self.asksForARenewal(retryHttp.statusCode, retryData, "
            + "onlyOnTheGuards401: onlyOnTheGuards401)"), request)
        let asks = try member("private static func asksForARenewal(", in: client)
        XCTAssertTrue(asks.contains("guard status == 401 else { return false } return !onlyOnTheGuards401 "
            + "|| DeletionWire.isGuardRefusal("), asks)
        XCTAssertEqual(count("onlyOnTheGuards401: true", in: client), 1, "another request that is not sent again")
    }
}
