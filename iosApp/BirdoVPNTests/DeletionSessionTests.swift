import XCTest

/// A deletion, and a hold, belong to the session they were begun in: they are
/// sent with that session's sign-in or not at all, and their answer counts
/// only there. After a sign-out, while nobody has signed in since, a confirmed
/// erasure is still finished and one that was not carried out says so.
///
/// The rule (`DeletionSession`) runs here for real, for the request and for
/// what comes back, with the real `DeletionSend`, over a stub wire and a phone
/// that is a count of sessions and a stored token. APIClient and AuthViewModel
/// cannot be compiled into this bundle, so where they ask is pinned by source at
/// the end.
final class DeletionSessionTests: XCTestCase {

    private static let url = URL(string: "https://api.example.test/api/v1/gdpr/delete")!

    // MARK: - The phone and the wire

    /// The stored access token, read from any thread, as the keychain is.
    private final class StoredToken: @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?

        func save(_ value: String?) {
            lock.lock(); defer { lock.unlock() }
            token = value
        }

        func read() -> String? {
            lock.lock(); defer { lock.unlock() }
            return token
        }

        /// A renewal stores its token only over the one it renewed.
        func renew(_ old: String, to new: String) {
            lock.lock(); defer { lock.unlock() }
            if token == old { token = new }
        }
    }

    /// The session count and the stored token move in one step on the main
    /// actor, as in AuthViewModel (pinned below).
    @MainActor
    private final class Phone {
        private(set) var epoch: UInt64 = 1
        nonisolated let stored = StoredToken()
        private var deletion: DeletionSession?
        /// What a confirmed erasure has done here, in order.
        private(set) var done: [DeletionSession.AfterErasure] = []

        init(signedInWith token: String) {
            stored.save(token)
        }

        func signOut() {
            epoch &+= 1
            deletion?.signedOut()
            stored.save(nil)
        }

        func signIn(with token: String) {
            stored.save(token)
            epoch &+= 1
        }

        /// The tap on "Delete My Account".
        func beginDeletion() -> DeletionSession {
            let session = DeletionSession(epoch: epoch, now: { self.epoch }, after: deletion)
            deletion = session
            return session
        }

        /// The server has confirmed the erasure: what
        /// `AuthViewModel.finishConfirmedDeletion` goes through.
        func finish(_ session: DeletionSession, signInUnderWay: Bool = false) {
            for step in session.afterErasure(signInUnderWay: signInUnderWay) {
                done.append(step)
                if step == .signOut { signOut() }
            }
        }
    }

    private typealias Change = (name: String, run: @MainActor @Sendable (Phone) -> Void)

    /// The app is signed out, and nobody has signed in since.
    private static let signOuts: [Change] = [
        ("signed out", { phone in phone.signOut() }),
        ("signed out twice, by two calls that met the same 401", { phone in
            phone.signOut()
            phone.signOut()
        }),
    ]

    /// Somebody has signed in since the tap.
    private static let signIns: [Change] = [
        ("another account", { phone in
            phone.signOut()
            phone.signIn(with: "token-B")
        }),
        ("the same account again", { phone in
            phone.signOut()
            phone.signIn(with: "token-A")
        }),
        ("another account, without a sign-out first", { phone in phone.signIn(with: "token-B") }),
        ("another account, signed out again", { phone in
            phone.signOut()
            phone.signIn(with: "token-B")
            phone.signOut()
        }),
        ("another account, without a sign-out first, signed out again", { phone in
            phone.signIn(with: "token-B")
            phone.signOut()
        }),
    ]

    /// The deletion's transport over `stored`: scripted answers, every request
    /// as it was sent, and what the person does meanwhile.
    private final class Wire: DeletionTransport, @unchecked Sendable {
        typealias Meanwhile = @MainActor @Sendable () -> Void

        private let lock = NSLock()
        private let stored: StoredToken
        private var answers: [Result<DeletionHTTPAnswer, any Error>]
        private let whileSending: Meanwhile?
        private let whileSendingAgain: Meanwhile?
        private let whileRenewing: Meanwhile?
        private let renewalRefusal: (any Error)?
        private(set) var bearers: [String?] = []
        private(set) var renewals = 0
        /// For every reading of the stored token: was it on the main thread?
        private(set) var readOnMain: [Bool] = []

        /// - Parameter whileSending: runs once, while the first request is out.
        /// - Parameter whileSendingAgain: the same for the second.
        init(_ stored: StoredToken,
             answers: [Result<DeletionHTTPAnswer, any Error>],
             whileSending: Meanwhile? = nil,
             whileSendingAgain: Meanwhile? = nil,
             whileRenewing: Meanwhile? = nil,
             renewalRefusal: (any Error)? = nil) {
            self.stored = stored
            self.answers = answers
            self.whileSending = whileSending
            self.whileSendingAgain = whileSendingAgain
            self.whileRenewing = whileRenewing
            self.renewalRefusal = renewalRefusal
        }

        func accessTokenStoredNow() -> String? {
            noteReading(onMain: Thread.isMainThread)
            return stored.read()
        }

        func sendDeletionRequest(_ request: URLRequest) async throws -> DeletionHTTPAnswer {
            let (count, answer) = record(request)
            if count == 1 { await whileSending?() }
            if count == 2 { await whileSendingAgain?() }
            return try answer.get()
        }

        func renewSessionForDeletion() async throws {
            noteRenewal()
            await whileRenewing?()
            if let renewalRefusal { throw renewalRefusal }
            stored.renew("token-A", to: "token-A-renewed")
        }

        private func noteReading(onMain: Bool) {
            lock.lock(); defer { lock.unlock() }
            readOnMain.append(onMain)
        }

        private func noteRenewal() {
            lock.lock(); defer { lock.unlock() }
            renewals += 1
        }

        private func record(_ request: URLRequest) -> (count: Int, answer: Result<DeletionHTTPAnswer, any Error>) {
            lock.lock(); defer { lock.unlock() }
            bearers.append(request.value(forHTTPHeaderField: "Authorization"))
            guard !answers.isEmpty else { return (bearers.count, .failure(URLError(.timedOut))) }
            return (bearers.count, answers.removeFirst())
        }
    }

    private struct Generic: Error, Equatable { let status: Int }

    private static func answer(_ status: Int, _ json: String = "{}") -> Result<DeletionHTTPAnswer, any Error> {
        .success(DeletionHTTPAnswer(status: status, body: Data(json.utf8), retryAfter: nil))
    }

    /// The JWT guard's 401: the access token has run out.
    private static let tokenRanOut = answer(401, #"{"statusCode":401,"message":"Unauthorized"}"#)
    private static let erased = answer(200, #"{"success":true}"#)

    private static func send(in session: DeletionSession, over wire: Wire) async throws -> DeletionHTTPAnswer {
        let body = DeleteAccountBody(password: "pw")
        let encoded = try JSONEncoder().encode(body)
        return try await DeletionSend.send(body, encoded: encoded, url: url, in: session, over: wire,
                                           otherError: { answer, _ -> Error in Generic(status: answer.status) })
    }

    /// Sends, and expects that the session was over before a request.
    private func assertSessionOver(in session: DeletionSession, over wire: Wire,
                                   _ message: String = "",
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Self.send(in: session, over: wire)
            XCTFail("expected DeletionSessionOver. \(message)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DeletionSessionOver, DeletionSessionOver(), message, file: file, line: line)
        }
    }

    // MARK: - The request carries the sign-in of its own session

    /// Signed out and in as somebody else between the tap and the request
    /// (Apple's sheet can stand between the two): nothing is sent.
    func testADeletionIsNotSentWithTheSignInOfALaterSession() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        await phone.signOut()
        await phone.signIn(with: "token-B")

        let wire = Wire(phone.stored, answers: [Self.erased])
        await assertSessionOver(in: session, over: wire)
        XCTAssertEqual(wire.bearers, [], "the deletion went out with another session's sign-in")
        XCTAssertEqual(phone.stored.read(), "token-B")
    }

    /// Nobody signed in: nothing is sent, not even without a token.
    func testADeletionIsNotSentAfterASignOut() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        await phone.signOut()

        let wire = Wire(phone.stored, answers: [Self.erased])
        await assertSessionOver(in: session, over: wire)
        XCTAssertEqual(wire.bearers, [])
    }

    /// The same person again is a new session too: the tap was in the old one.
    func testTheSameAccountSignedInAgainIsANewSession() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        await phone.signOut()
        await phone.signIn(with: "token-A")

        let wire = Wire(phone.stored, answers: [Self.erased])
        await assertSessionOver(in: session, over: wire)
        XCTAssertEqual(wire.bearers, [])
    }

    /// The session ends while the first request is out, and its answer asks for
    /// a renewal: the later session's sign-in is not renewed for it, and the
    /// deletion is not sent again.
    func testADeletionIsNotSentAgainInALaterSession() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased], whileSending: {
            phone.signOut()
            phone.signIn(with: "token-B")
        })
        await assertSessionOver(in: session, over: wire)
        XCTAssertEqual(wire.bearers, ["Bearer token-A"], "the deletion was sent again with another session's sign-in")
        XCTAssertEqual(wire.renewals, 0, "another session's sign-in was renewed for this deletion")
    }

    /// The 401 comes after somebody has signed in, the same account too: that
    /// sign-in is neither renewed nor used for the deletion.
    func testA401AfterAnySignInIsNotFollowedByASecondRequest() async {
        for change in Self.signIns {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased], whileSending: { change.run(phone) })
            await assertSessionOver(in: session, over: wire, change.name)
            XCTAssertEqual(wire.bearers, ["Bearer token-A"], change.name)
            XCTAssertEqual(wire.renewals, 0, change.name)
        }
    }

    /// The 401 comes first, and somebody signs in while the sign-in is renewed
    /// for it: no second request, for the same account neither.
    func testA401BeforeAnySignInIsNotFollowedByASecondRequest() async {
        for change in Self.signIns {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased], whileRenewing: { change.run(phone) })
            await assertSessionOver(in: session, over: wire, change.name)
            XCTAssertEqual(wire.bearers, ["Bearer token-A"], change.name)
        }
    }

    /// The session ends during the renewal. The renewal returns normally: a
    /// valid sign-in is stored, but it is not this deletion's.
    func testARenewalThatEndsInALaterSessionIsNotFollowedByASecondRequest() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased], whileRenewing: {
            phone.signOut()
            phone.signIn(with: "token-B")
        })
        await assertSessionOver(in: session, over: wire)
        XCTAssertEqual(wire.renewals, 1)
        XCTAssertEqual(wire.bearers, ["Bearer token-A"], "the deletion was sent again with another session's sign-in")
        XCTAssertEqual(phone.stored.read(), "token-B")
    }

    /// Signed out during the renewal, and nobody signed in since.
    func testARenewalThatEndsSignedOutIsNotFollowedByASecondRequest() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased], whileRenewing: { phone.signOut() })
        await assertSessionOver(in: session, over: wire)
        XCTAssertEqual(wire.bearers, ["Bearer token-A"])
        XCTAssertNil(phone.stored.read())
    }

    /// The session's own renewal is allowed: the same person's new token.
    func testTheSessionsOwnRenewalIsFollowedByTheSecondRequest() async throws {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased])
        let answer = try await Self.send(in: session, over: wire)
        XCTAssertEqual(answer.status, 200)
        XCTAssertEqual(wire.renewals, 1)
        XCTAssertEqual(wire.bearers, ["Bearer token-A", "Bearer token-A-renewed"])
        let current = await session.isCurrent
        XCTAssertTrue(current, "the session's own renewal ended it")
    }

    /// One renewal and one second request, never a third: a session that is
    /// refused again right after its renewal has ended.
    func testThereIsAtMostOneSecondRequest() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.tokenRanOut, Self.erased])
        do {
            _ = try await Self.send(in: session, over: wire)
            XCTFail("a third request was sent")
        } catch {
            XCTAssertEqual(error as? DeletionStepUpFailure, .sessionEnded)
        }
        XCTAssertEqual(wire.bearers, ["Bearer token-A", "Bearer token-A-renewed"])
        XCTAssertEqual(wire.renewals, 1)
    }

    /// Another call renewed the same session between the tap and the request.
    func testARenewalBeforeTheRequestIsStillTheSameSession() async throws {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        phone.stored.renew("token-A", to: "token-A-renewed")
        let wire = Wire(phone.stored, answers: [Self.erased])
        _ = try await Self.send(in: session, over: wire)
        XCTAssertEqual(wire.bearers, ["Bearer token-A-renewed"])
    }

    /// The comparison and the reading of the token are one step on the main
    /// actor, where every sign-in and sign-out is one step as well.
    func testTheTokenIsReadOnTheMainActor() async throws {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased])
        _ = try await Self.send(in: session, over: wire)
        XCTAssertEqual(wire.readOnMain, [true, true], "a sign-in could come between the comparison and the reading")
    }

    /// A change of session at any moment: whatever went out carried the sign-in
    /// of the session of the tap.
    func testAChangeOfSessionAtAnyMomentSendsNothingWithTheLaterSignIn() async {
        for round in 0..<200 {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.tokenRanOut, Self.erased])
            let change = Task { @MainActor in
                for _ in 0..<(round % 8) { await Task.yield() }
                phone.signOut()
                phone.signIn(with: "token-B")
            }
            _ = try? await Self.send(in: session, over: wire)
            await change.value
            for bearer in wire.bearers {
                XCTAssertTrue(bearer == "Bearer token-A" || bearer == "Bearer token-A-renewed",
                              "round \(round): a request went out without the sign-in of its session")
            }
            XCTAssertEqual(phone.stored.read(), "token-B", "round \(round)")
        }
    }

    // MARK: - The answer counts in its own session only

    /// What the app is told of a deletion's end, by the way AuthViewModel asks
    /// for it: `DeletionSession.answer`, around the request.
    private enum Told: Equatable {
        /// The 2xx of the server.
        case answered(Int)
        /// An error, as the app routes it: this is what shows a text, a field
        /// or the hold, and what takes the tunnel down after a lost answer.
        case failed(DeletionFailureRoute)
        /// Nothing to act on.
        case sessionOver
    }

    private static func told(in session: DeletionSession, over wire: Wire) async -> Told {
        do {
            let answer = try await session.answer(isErasure: true) { @MainActor () async throws -> DeletionHTTPAnswer in
                let answer = try await Self.send(in: session, over: wire)
                // As APIClient.deleteAccount: a hold is not an erasure.
                switch DeletionHold.classifySuccess(status: answer.status, body: answer.body) {
                case .deletion: return answer
                case .held(let pending): throw DeletionHoldRefusal.alreadyPending(pending)
                case .unreadableHold: throw DeletionHoldRefusal.alreadyPending(nil)
                }
            }
            return .answered(answer.status)
        } catch is DeletionSessionOver {
            return .sessionOver
        } catch {
            return .failed(AccountDeletion.route(error))
        }
    }

    /// Every way a deletion can end, and what the app is told of it.
    private static let endings: [(name: String, answers: [Result<DeletionHTTPAnswer, any Error>], told: Told)] = [
        ("erased", [erased], .answered(200)),
        ("held", [answer(202, #"{"status":"change_pending"}"#)], .failed(.held(nil))),
        ("a code is asked for", [answer(403, #"{"error":"two_factor_required"}"#)], .failed(.refusal(.twoFactorRequired))),
        ("wrong password",
         [answer(401, #"{"statusCode":401,"message":"Incorrect password","details":{"stepUp":["password"]}}"#)],
         .failed(.failed)),
        ("server error", [answer(500)], .failed(.failed)),
        ("no answer", [.failure(URLError(.timedOut))], .failed(.outcomeUnknown)),
        ("connection lost", [.failure(URLError(.networkConnectionLost))], .failed(.outcomeUnknown)),
    ]

    /// The person leaves while the request is out. It carried the right
    /// sign-in and may have done its work on the server; the app is told
    /// nothing that it could act on, whatever comes back.
    func testNoAnswerIsHandedToALaterSession() async {
        for change in Self.signIns {
            for ending in Self.endings {
                let name = "\(ending.name), \(change.name)"
                let phone = await Phone(signedInWith: "token-A")
                let session = await phone.beginDeletion()
                let wire = Wire(phone.stored, answers: ending.answers, whileSending: { change.run(phone) })
                let told = await Self.told(in: session, over: wire)
                XCTAssertEqual(told, .sessionOver, "\(name): handed to another session")
                XCTAssertEqual(wire.bearers, ["Bearer token-A"], name)
                await phone.finish(session)
                let done = await phone.done
                XCTAssertEqual(done, [], "\(name): the device of a later session was changed")
                let says = await session.endedUnsent
                XCTAssertFalse(says, "\(name): said to a later session")
            }
        }
    }

    /// After a sign-out alone only the server's yes is handed over. Everything
    /// else is dropped, and none of it is taken for a deletion that was not sent.
    func testOnlyAConfirmedErasureIsHandedOverAfterASignOut() async {
        for change in Self.signOuts {
            for ending in Self.endings {
                let name = "\(ending.name), \(change.name)"
                let phone = await Phone(signedInWith: "token-A")
                let session = await phone.beginDeletion()
                let wire = Wire(phone.stored, answers: ending.answers, whileSending: { change.run(phone) })
                let told = await Self.told(in: session, over: wire)
                let expected: Told = ending.told == .answered(200) ? .answered(200) : .sessionOver
                XCTAssertEqual(told, expected, name)
                let says = await session.endedUnsent
                XCTAssertFalse(says, "\(name): the request was read, or may have been")
            }
        }
    }

    /// A hold is not an erasure: after a sign-out its answer counts for nobody.
    func testTheAnswerOfAHoldIsNotHandedOverAfterASignOut() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        do {
            _ = try await session.answer { @MainActor () async throws -> Int in
                phone.signOut()
                return 202
            }
            XCTFail("the hold was handed over")
        } catch {
            XCTAssertEqual(error as? DeletionSessionOver, DeletionSessionOver())
        }
        let says = await session.endedUnsent
        XCTAssertFalse(says, "the hold was filed")
    }

    /// In its own session every answer arrives as it is.
    func testEveryAnswerArrivesInItsOwnSession() async {
        for ending in Self.endings {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: ending.answers)
            let told = await Self.told(in: session, over: wire)
            XCTAssertEqual(told, ending.told, ending.name)
            XCTAssertEqual(wire.bearers, ["Bearer token-A"], ending.name)
        }
    }

    // MARK: - What is left to do for a confirmed erasure

    /// In its own session: everything, in this order.
    func testAConfirmedErasureEndsItsOwnSession() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.erased])
        let told = await Self.told(in: session, over: wire)
        XCTAssertEqual(told, .answered(200))
        await phone.finish(session)
        let done = await phone.done
        XCTAssertEqual(done, [.deviceIdentity, .tunnel, .numbers, .signOut, .billing])
        XCTAssertNil(phone.stored.read())
    }

    /// The erasure ends every session on the server, so another call of the app
    /// can meet its 401 first and sign out before the yes arrives. The rest is
    /// still done; the VPN and the sign-in went with the sign-out.
    func testAConfirmedErasureIsFinishedAfterASignOut() async {
        for change in Self.signOuts {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.erased], whileSending: { change.run(phone) })
            let told = await Self.told(in: session, over: wire)
            XCTAssertEqual(told, .answered(200), "\(change.name): the server's yes was thrown away")
            await phone.finish(session)
            let done = await phone.done
            XCTAssertEqual(done, [.deviceIdentity, .numbers, .billing], change.name)
        }
    }

    /// Asked when it is done, not when the answer came: a sign-in between the
    /// two leaves nothing to do.
    func testAConfirmedErasureChangesNothingOnceSomebodyHasSignedIn() async {
        for change in Self.signIns {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.erased])
            let told = await Self.told(in: session, over: wire)
            XCTAssertEqual(told, .answered(200))
            await change.run(phone)
            let before = phone.stored.read()
            await phone.finish(session)
            let done = await phone.done
            XCTAssertEqual(done, [], change.name)
            XCTAssertEqual(phone.stored.read(), before, change.name)
        }
    }

    /// The answer was lost in the session of the tap, and the check finds out
    /// afterwards that the account is gone: the same rule.
    func testAnErasureThatIsFoundOutLaterFollowsTheSameRule() async {
        let cases: [(changes: [Change], left: [DeletionSession.AfterErasure])] = [
            (Self.signOuts, [.deviceIdentity, .numbers, .billing]),
            (Self.signIns, []),
        ]
        for (changes, left) in cases {
            for change in changes {
                let phone = await Phone(signedInWith: "token-A")
                let session = await phone.beginDeletion()
                let wire = Wire(phone.stored, answers: [.failure(URLError(.timedOut))])
                let told = await Self.told(in: session, over: wire)
                XCTAssertEqual(told, .failed(.outcomeUnknown), change.name)
                await change.run(phone)
                let says = await session.endedUnsent
                XCTAssertFalse(says, change.name)
                let asksOn = await session.nobodySignedInSince
                XCTAssertEqual(asksOn, !left.isEmpty, change.name)
                await phone.finish(session)
                let done = await phone.done
                XCTAssertEqual(done, left, change.name)
            }
        }
    }

    /// Somebody is signing in and has named the device already: it keeps the
    /// identity that this sign-in was sent with. In its own session it never does.
    func testASignInUnderWayKeepsTheDeviceIdentity() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let own = await session.afterErasure(signInUnderWay: true)
        XCTAssertEqual(own, [.deviceIdentity, .tunnel, .numbers, .signOut, .billing])
        await phone.signOut()
        await phone.finish(session, signInUnderWay: true)
        let done = await phone.done
        XCTAssertEqual(done, [.numbers, .billing])
    }

    // MARK: - What is said when nothing was deleted

    /// Signed out, and the server has read nothing of the deletion: it says so.
    /// Once somebody has signed in it says nothing.
    func testADeletionThatWasNotCarriedOutSaysSoAfterASignOut() async {
        for (changes, says) in [(Self.signOuts, true), (Self.signIns, false)] {
            for change in changes {
                // Before the first request.
                var phone = await Phone(signedInWith: "token-A")
                var session = await phone.beginDeletion()
                await change.run(phone)
                var wire = Wire(phone.stored, answers: [Self.erased])
                await assertEnds(unsent: says, in: session, over: wire, "not sent, \(change.name)")

                // Turned away, and the session ends before the renewal...
                phone = await Phone(signedInWith: "token-A")
                session = await phone.beginDeletion()
                wire = Self.wire(phone, answers: [Self.tokenRanOut, Self.erased], sending: change)
                await assertEnds(unsent: says, in: session, over: wire, "before the renewal, \(change.name)")

                // ... or during it...
                phone = await Phone(signedInWith: "token-A")
                session = await phone.beginDeletion()
                wire = Self.wire(phone, answers: [Self.tokenRanOut, Self.erased], renewing: change)
                await assertEnds(unsent: says, in: session, over: wire, "during the renewal, \(change.name)")

                // ... or because of it: another call got the same refusal.
                phone = await Phone(signedInWith: "token-A")
                session = await phone.beginDeletion()
                wire = Self.wire(phone, answers: [Self.tokenRanOut], renewing: change,
                                 renewalRefusal: DeletionStepUpFailure.sessionEnded)
                await assertEnds(unsent: says, in: session, over: wire, "renewal refused, \(change.name)")
            }
        }
    }

    private static func wire(_ phone: Phone, answers: [Result<DeletionHTTPAnswer, any Error>],
                             sending: Change? = nil, renewing: Change? = nil,
                             renewalRefusal: (any Error)? = nil) -> Wire {
        Wire(phone.stored, answers: answers,
             whileSending: { sending?.run(phone) },
             whileRenewing: { renewing?.run(phone) },
             renewalRefusal: renewalRefusal)
    }

    private func assertEnds(unsent: Bool, in session: DeletionSession, over wire: Wire, _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) async {
        let told = await Self.told(in: session, over: wire)
        XCTAssertEqual(told, .sessionOver, message, file: file, line: line)
        let says = await session.endedUnsent
        XCTAssertEqual(says, unsent, message, file: file, line: line)
    }

    /// In its own session the dialog says how it ended, never this sentence.
    func testNothingIsSaidAboutASignOutInItsOwnSession() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let begun = await session.endedUnsent
        XCTAssertFalse(begun)
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut], renewalRefusal: DeletionStepUpFailure.sessionEnded)
        let told = await Self.told(in: session, over: wire)
        XCTAssertEqual(told, .failed(.failed))
        let ended = await session.endedUnsent
        XCTAssertFalse(ended)
    }

    /// The second request went out and its answer was lost, and then the app is
    /// signed out: whether the account is gone is not known, so nothing is said.
    func testALostAnswerNeverSaysThatNothingWasDeleted() async {
        let phone = await Phone(signedInWith: "token-A")
        let session = await phone.beginDeletion()
        let wire = Wire(phone.stored, answers: [Self.tokenRanOut, .failure(URLError(.timedOut))],
                        whileSendingAgain: { phone.signOut() })
        let told = await Self.told(in: session, over: wire)
        XCTAssertEqual(told, .sessionOver)
        XCTAssertEqual(wire.bearers.count, 2)
        let says = await session.endedUnsent
        XCTAssertFalse(says)
    }

    /// A second try in the same session is turned away and the app is signed
    /// out. What is said depends on how the first one went: after a lost answer,
    /// or one that proves nothing, the account may be gone.
    func testAnEarlierTryThatMayHaveCountedKeepsTheSecondOneSilent() async {
        let tries: [(name: String, first: Result<DeletionHTTPAnswer, any Error>, says: Bool)] = [
            ("lost answer", .failure(URLError(.timedOut)), false),
            ("connection lost", .failure(URLError(.networkConnectionLost)), false),
            ("server error", Self.answer(500), false),
            ("held", Self.answer(202, #"{"status":"change_pending"}"#), false),
            ("a code was asked for", Self.answer(403, #"{"error":"two_factor_required"}"#), true),
            ("too many tries", Self.answer(429), true),
            ("the server could not check", Self.answer(503), true),
            ("offline", .failure(URLError(.notConnectedToInternet)), true),
        ]
        for earlier in tries {
            let phone = await Phone(signedInWith: "token-A")
            let first = await phone.beginDeletion()
            _ = await Self.told(in: first, over: Wire(phone.stored, answers: [earlier.first]))
            let second = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.tokenRanOut], whileSending: { phone.signOut() })
            let told = await Self.told(in: second, over: wire)
            XCTAssertEqual(told, .sessionOver, earlier.name)
            let says = await second.endedUnsent
            XCTAssertEqual(says, earlier.says, earlier.name)
        }
    }

    /// How a deletion of an earlier session went is not this one's.
    func testALostAnswerOfAnEarlierSessionIsNotThisOnes() async {
        let phone = await Phone(signedInWith: "token-A")
        let earlier = await phone.beginDeletion()
        _ = await Self.told(in: earlier, over: Wire(phone.stored, answers: [.failure(URLError(.timedOut))]))
        await phone.signOut()
        await phone.signIn(with: "token-A")
        let session = await phone.beginDeletion()
        await phone.signOut()
        let says = await session.endedUnsent
        XCTAssertTrue(says)
    }

    func testTheSentenceSaysWhatHappenedAndWhatToDo() {
        XCTAssertEqual(DeletionSessionCopy.notDeleted,
                       "Your account was not deleted, because you were signed out first. Sign in again to delete it.")
    }

    // MARK: - The renewal

    /// A renewal that the server refused after the person had left says nothing
    /// about the session that is here now. In its own session it is the answer.
    func testARefusedRenewalCountsInItsOwnSessionOnly() async {
        for leaves in [false, true] {
            let phone = await Phone(signedInWith: "token-A")
            let session = await phone.beginDeletion()
            let wire = Wire(phone.stored, answers: [Self.tokenRanOut], whileRenewing: {
                guard leaves else { return }
                phone.signOut()
                phone.signIn(with: "token-B")
            }, renewalRefusal: DeletionStepUpFailure.sessionEnded)
            let told = await Self.told(in: session, over: wire)
            XCTAssertEqual(told, leaves ? .sessionOver : .failed(.failed))
            XCTAssertEqual(wire.renewals, 1)
            XCTAssertEqual(wire.bearers, ["Bearer token-A"])
        }
    }

    /// A deletion begun in the later session is its own.
    func testALaterSessionsDeletionIsNotTheEarlierOnes() async throws {
        let phone = await Phone(signedInWith: "token-A")
        let earlier = await phone.beginDeletion()
        await phone.signOut()
        await phone.signIn(with: "token-B")
        let later = await phone.beginDeletion()

        let wire = Wire(phone.stored, answers: [Self.erased])
        _ = try await Self.send(in: later, over: wire)
        XCTAssertEqual(wire.bearers, ["Bearer token-B"])
        let earlierCounts = await earlier.isCurrent
        let laterCounts = await later.isCurrent
        XCTAssertFalse(earlierCounts)
        XCTAssertTrue(laterCounts)
    }

    /// Nobody left to ask is not the session of the tap.
    func testNobodyToAskIsNotTheSessionOfTheTap() async {
        let session = await DeletionSession(epoch: 0, now: { nil })
        let current = await session.isCurrent
        XCTAssertFalse(current)
    }

    /// A request that was not sent is not a lost answer: nothing is checked and
    /// no tunnel is taken down for it.
    func testARequestThatWasNotSentIsNotALostAnswer() {
        XCTAssertFalse(AccountDeletion.outcomeIsUnknown(DeletionSessionOver()))
        XCTAssertEqual(AccountDeletion.route(DeletionSessionOver()), .failed)
        XCTAssertFalse(DeletionAppleFlow.mayFallBackWithoutNonce(after: DeletionSessionOver(), enforced: false),
                       "Apple's sheet would be shown to another session")
    }

    // MARK: - Where the app asks (source pins)

    /// A source file without its comments.
    private func code(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/DeletionSessionTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        return SwiftSourceScan.code(text)
    }

    /// The member starting at `signature`, up to its closing brace, with every
    /// run of white space as one space: what stands next to each other here
    /// runs one after the other.
    private func member(_ signature: String, in text: String,
                        file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = text.range(of: signature),
              let end = text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex) else {
            XCTFail("not found: \(signature)", file: file, line: line)
            return ""
        }
        return text[start.lowerBound..<end.upperBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func count(_ part: String, in text: String) -> Int {
        text.components(separatedBy: part).count - 1
    }

    private let asks = "guard session.isCurrent else { return }"

    /// What `DeletionSession.accessToken` relies on: the session count moves in
    /// one step with the stored sign-in, at every sign-in and at a sign-out.
    func testTheSessionMovesInOneStepWithTheStoredSignIn() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        for signature in ["func acknowledgeAnonymousId() {", "private func completeAuthentication("] {
            let signIn = member(signature, in: auth)
            let saved = try XCTUnwrap(signIn.range(of: "keychain.save(accessToken:"), signature)
            let moved = try XCTUnwrap(signIn.range(of: "sessionEpoch &+= 1"), signature)
            guard saved.upperBound < moved.lowerBound else {
                return XCTFail("\(signature) moves the session before the sign-in is stored")
            }
            XCTAssertFalse(signIn[saved.upperBound..<moved.lowerBound].contains("await "),
                           "\(signature) waits between the stored sign-in and the session count")
        }
        let signOut = member("private func completeLocalLogout() {", in: auth)
        let moved = try XCTUnwrap(signOut.range(of: "sessionEpoch &+= 1"))
        let wiped = try XCTUnwrap(signOut.range(of: "LocalSignOut.wipe(keychain)"))
        guard moved.upperBound < wiped.lowerBound else {
            return XCTFail("the sign-out wipes before the session count moves")
        }
        XCTAssertFalse(signOut[moved.upperBound..<wiped.lowerBound].contains("await "))
        XCTAssertTrue(signOut.contains("sessionEpoch &+= 1 deletionSession?.signedOut() LocalSignOut.wipe(keychain)"),
                      "the deletion takes a sign-out for a sign-in")
        XCTAssertEqual(count("deletionSession?.signedOut()", in: auth), 1)
    }

    /// The session is taken at the tap, and an old deletion's end does not free
    /// the button of a later one.
    func testTheSessionIsTakenAtTheTap() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let begin = member("private func beginDeletion() -> DeletionSession {", in: auth)
        XCTAssertTrue(begin.contains(
            "DeletionSession(epoch: sessionEpoch, now: { [weak self] in self?.sessionEpoch }, after: deletionSession)"), begin)
        let end = member("private func endDeletion(_ session: DeletionSession) {", in: auth)
        XCTAssertTrue(end.contains("guard deletionSession === session else { return }"), end)
        for signature in ["func requestDeletionHold(password: String?) {", "func deleteAccount(password: String?,"] {
            let body = member(signature, in: auth)
            let taken = try XCTUnwrap(body.range(of: "let session = beginDeletion()"), signature)
            let work = try XCTUnwrap(body.range(of: "Task { [weak self"), signature)
            XCTAssertLessThan(taken.lowerBound, work.lowerBound, "\(signature) takes the session after the tap")
            XCTAssertTrue(body.contains("defer { self.endDeletion(session) }"), signature)
            XCTAssertFalse(body.contains("isDeleting = "), "\(signature) sets the flag past the deletion's session")
        }
    }

    /// The deletion asks after every wait, right before it changes anything.
    func testTheDeletionAsksAfterEveryWait() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let delete = member("func deleteAccount(password: String?,", in: auth)
        XCTAssertTrue(delete.contains(
            "guard session.isCurrent, await runAppleReauthStepIfNeeded(in: session), session.isCurrent "
                + "else { sayNothingWasDeleted(in: session) return } let apple = deletionApple.takeForSending()"), delete)
        XCTAssertTrue(delete.contains(
            "let stillBilling = try await session.answer(isErasure: true) { "
                + "try await self.api.deleteAccount(password: password,"), delete)
        XCTAssertTrue(delete.contains("begunIn: session) } finishConfirmedDeletion(of: session,"), delete)
        XCTAssertTrue(delete.contains("} catch is DeletionSessionOver { sayNothingWasDeleted(in: session) } "
                                        + "catch { switch AccountDeletion.route(error) {"), delete)
        XCTAssertTrue(delete.contains("await reloadPendingDeletion() \(asks) if let listed"), delete)
        XCTAssertTrue(delete.contains("await resolveUnknownDeletionOutcome(in: session,"), delete)
        XCTAssertEqual(count("await ", in: delete), 5, "a new wait needs its own question after it")

        let lost = member("private func resolveUnknownDeletionOutcome(in session: DeletionSession,", in: auth)
        XCTAssertTrue(lost.contains(
            "await probeAccountAfterLostDeletionAnswer(in: session) "
                + "guard probe == .gone || probe == .signedOutInDoubt || session.isCurrent else { return } switch probe { "
                + "case .gone: finishConfirmedDeletion(of: session,"), lost)
        XCTAssertEqual(count("await ", in: lost), 1, "a new wait needs its own question after it")
        let probe = member("private func probeAccountAfterLostDeletionAnswer(in session: DeletionSession)", in: auth)
        XCTAssertTrue(probe.contains("mayAsk: { session.nobodySignedInSince }"), probe)
    }

    /// Where the sentence is shown: on the sign-in sheet when that is up, else
    /// in the alert of a sign-out. Both go with the next sign-in.
    func testNothingWasDeletedIsSaidWhereASignOutIsExplained() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let says = member("private func sayNothingWasDeleted(in session: DeletionSession) {", in: auth)
        XCTAssertTrue(says.contains("{ guard session.endedUnsent else { return } if isPresentingSignIn { "
                                      + "error = DeletionSessionCopy.notDeleted } else {"), says)
        XCTAssertTrue(says.contains("signedOutNotice = [signedOutNotice, DeletionSessionCopy.notDeleted]"), says)
        XCTAssertEqual(count("DeletionSessionCopy.notDeleted", in: auth), 2, "said somewhere else")
        XCTAssertTrue(auth.contains("didSet { if isLoggedIn { signedOutNotice = nil } }"))
        XCTAssertTrue(member("private func completeAuthentication(", in: auth).contains(" error = nil "))
    }

    /// The alert about subscriptions that go on costing money waits behind the
    /// sign-in sheet, also while that closes, and then comes.
    func testTheBillingAlertComesOnceTheSignInSheetIsGone() throws {
        for (asked, onScreen, shown) in [(false, false, true), (true, false, false),
                                         (true, true, false), (false, true, false)] {
            XCTAssertEqual(StoreBillingNotice.isShown(waiting: true, sheetAskedFor: asked, sheetOnScreen: onScreen),
                           shown, "asked for: \(asked), on the screen: \(onScreen)")
            XCTAssertFalse(StoreBillingNotice.isShown(waiting: false, sheetAskedFor: asked, sheetOnScreen: onScreen))
        }
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(auth.contains("StoreBillingNotice.isShown(waiting: !storeSubscriptionsStillBilling.isEmpty, "
                                      + "sheetAskedFor: isPresentingSignIn, sheetOnScreen: signInSheetOnScreen)"))
        XCTAssertTrue(auth.contains("func signInSheetAppeared() { signInSheetOnScreen = true }"))
        XCTAssertTrue(auth.contains("func signInSheetGone() { signInSheetOnScreen = false }"))
        let shell = try code("iosApp/ContentView.swift").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(shell.contains("onDismiss: { authVM.dismissSignIn() authVM.signInSheetGone() }"))
        XCTAssertTrue(shell.contains(".modifier(SignInSheetSizing()) .onAppear { authVM.signInSheetAppeared() } }"))
        XCTAssertTrue(shell.contains("get: { authVM.showsStoreBillingNotice }, set: { presented in "
                                       + "if !presented, authVM.showsStoreBillingNotice { "
                                       + "authVM.storeSubscriptionsStillBilling = [] }"))
    }

    /// The Apple step: no sheet and no word for a later session.
    func testTheAppleStepAsksAfterEveryWait() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let step = member("private func runAppleReauthStepIfNeeded(in session: DeletionSession) async -> Bool {", in: auth)
        XCTAssertTrue(step.contains("api.deletionAppleNonce(begunIn: session)"), step)
        XCTAssertTrue(step.contains(
            "try await session.check() return try await apple.credentialForAccountDeletion("), step)
        XCTAssertTrue(step.contains("} catch { guard session.isCurrent else { return false }"), step)
        XCTAssertTrue(step.contains("guard session.isCurrent else { return false } deletionApple.record("), step)
    }

    /// The hold "Delete in 24 hours", the same way.
    func testTheHoldAsksAfterEveryWait() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let hold = member("func requestDeletionHold(password: String?) {", in: auth)
        XCTAssertTrue(hold.contains(
            "let answer = try await session.answer { try await self.api.requestDeletionHold("), hold)
        XCTAssertTrue(hold.contains("begunIn: session) } showDeletionHold(answer.pending"), hold)
        XCTAssertTrue(hold.contains("} catch is DeletionSessionOver { sayNothingWasDeleted(in: session) } "
                                      + "catch let refusal as DeletionRefusal {"), hold)
        XCTAssertTrue(hold.contains("await reloadPendingDeletion() \(asks) if let pending"), hold)
        XCTAssertEqual(count("await ", in: hold), 4, "a new wait needs its own question after it")
    }

    /// The confirmed end goes through `DeletionSession.afterErasure`, each step
    /// once and only there, with no wait in between; the request itself changes
    /// nothing on the device.
    func testTheConfirmedEndDoesWhatIsLeftAndNothingElse() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let finish = member("private func finishConfirmedDeletion(", in: auth)
        XCTAssertTrue(finish.contains("let signInUnderWay = isLoading || requiresTwoFactor || createdAnonymousId != nil "
                                        + "for step in session.afterErasure(signInUnderWay: signInUnderWay) { switch step {"), finish)
        for step in ["case .deviceIdentity: api.resetDeviceIdentity() case",
                     "case .tunnel: _ = tearDownTunnel() case",
                     "case .numbers: keychain.clearAnonymousId() keychain.clearKeptNumber() keptNumber = nil case",
                     "case .signOut: completeLocalLogout() case",
                     "case .billing: storeSubscriptionsStillBilling = stillBilling if isPresentingSignIn, "] {
            XCTAssertTrue(finish.contains(step), step)
        }
        XCTAssertFalse(finish.contains("storeSubscriptionsStillBilling = []"), "the alert would never come")
        XCTAssertFalse(finish.contains("await "), "somebody could sign in between the question and the work")
        let identity = try XCTUnwrap(finish.range(of: "api.resetDeviceIdentity()"))
        let signedOut = try XCTUnwrap(finish.range(of: "completeLocalLogout()"))
        XCTAssertLessThan(identity.lowerBound, signedOut.lowerBound)
        XCTAssertEqual(count("resetDeviceIdentity()", in: auth), 1)
        let client = try code("iosApp/Services/APIClient.swift")
        XCTAssertFalse(member("func deleteAccount(password: String?,", in: client).contains("resetDeviceIdentity"))
    }

    /// APIClient reads the token of a deletion, of a hold and of the nonce for
    /// Apple's sheet through the session, first time and again.
    func testTheClientReadsTheTokenThroughTheSession() throws {
        let client = try code("iosApp/Services/APIClient.swift")
        XCTAssertTrue(member("func deleteAccount(password: String?,", in: client).contains("in: begunIn, over: self,"))
        for signature in ["func requestDeletionHold(", "func deletionAppleNonce(begunIn: DeletionSession)"] {
            XCTAssertTrue(member(signature, in: client).contains("begunIn: begunIn )"), signature)
        }
        let request = member("private func performRequestAnswer(", in: client)
        XCTAssertEqual(count("= try await accessToken(begunIn: begunIn) {", in: request), 2)
        XCTAssertFalse(request.contains("keychain.accessToken"), "a request reads the token past the session")
        for (answer, turnedAway, next) in [("http", "turnedAway", "let isStructuredRefusal"),
                                           ("retryHttp", "turnedAwayAgain", "guard (200...299)")] {
            XCTAssertTrue(request.contains("try await begunIn?.answered(\(answer).statusCode, "
                                             + "turnedAway: \(turnedAway)) \(next)"),
                          "a later session's sign-in is renewed for this request")
        }
        let token = member("private func accessToken(begunIn: DeletionSession?) async throws -> String? {", in: client)
        XCTAssertTrue(token.contains("return try await begunIn.accessToken { keychain.accessToken }"), token)
    }
}
