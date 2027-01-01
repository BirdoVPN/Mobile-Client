import XCTest

/// A renewal of the session that gets no answer asks again by itself
/// (`RenewalTries`). Every request has the whole 15 seconds (`RenewalLimit`),
/// and every one goes out inside the 30 seconds in which the server does not
/// take a spent refresh token for a theft. It stays one renewal for everybody
/// who waits, and only a refusal signs somebody out.
final class RenewalTriesTests: XCTestCase {
    /// A clock that only the test moves. A request and the count of its seconds
    /// run side by side, and both look at it.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Duration = .zero

        var now: Duration {
            lock.withLock { time }
        }

        func advance(by step: Duration) {
            lock.withLock { time += step }
        }
    }

    /// What becomes of a request, and when, counted from its start (less than
    /// its limit). Without an outcome it stays silent and ends at its limit.
    private struct Request: Sendable {
        var outcome: Result<Int, any Error>?
        var after: Duration = .zero

        static let silent = Request()

        static func answered(_ status: Int, after: Duration) -> Request {
            Request(outcome: .success(status), after: after)
        }

        static func failed(_ code: URLError.Code, after: Duration = .zero) -> Request {
            Request(outcome: .failure(URLError(code)), after: after)
        }
    }

    /// One phone with a clock of its own. Its renewal is the app's: the tries,
    /// and each request inside the app's own limit. It runs in one task, so
    /// nothing here is used by two at once.
    private final class Phone: @unchecked Sendable {
        private var requests: [Request]
        /// The session is still the same, and no sign-out has begun.
        var isOurs = true
        /// The phone sleeps in every pause.
        var asleepFor: Duration = .zero
        /// How long one second that the app counts really takes.
        var second: Duration = .seconds(1)
        private let clock = Clock()
        /// When each request went out, and how long it was under way.
        private(set) var sent: [Duration] = []
        private(set) var took: [Duration] = []
        private(set) var lost = 0

        init(_ requests: [Request]) {
            self.requests = requests
        }

        func renew() async throws -> Int {
            let clock = self.clock
            let asleepFor = self.asleepFor
            return try await RenewalTries(elapsed: { clock.now },
                                          pause: { clock.advance(by: $0 + asleepFor) }).answer(
                ask: { try await self.send() },
                lost: { self.lost += 1 },
                mayAskAgain: { self.isOurs })
        }

        private func send() async throws -> Int {
            let clock = self.clock
            let second = self.second
            let sentAt = clock.now
            let request = requests.removeFirst()
            sent.append(sentAt)
            defer { took.append(clock.now - sentAt) }
            return try await RenewalLimit.within(RenewalLimit.seconds, ask: { () async throws -> Int in
                guard let outcome = request.outcome else {
                    try await Task.sleep(for: .seconds(600))
                    throw CancellationError()
                }
                while clock.now - sentAt < request.after { try await Task.sleep(for: .milliseconds(1)) }
                return try outcome.get()
            }, second: {
                // What comes in this second comes in it: the count waits there.
                if request.outcome != nil, clock.now - sentAt >= request.after {
                    try await Task.sleep(for: .seconds(600))
                }
                clock.advance(by: second)
            })
        }
    }

    private func assertFails(_ phone: Phone, with code: URLError.Code, line: UInt = #line) async {
        do {
            let answer = try await phone.renew()
            XCTFail("answered: \(answer)", line: line)
        } catch {
            XCTAssertEqual((error as? URLError)?.code, code, line: line)
        }
    }

    // MARK: - When it asks again

    /// The answer to the first request is lost. The second goes out inside the
    /// 30 seconds, and its answer is the renewal's.
    func testALostAnswerIsAskedForAgainInTime() async throws {
        let phone = Phone([.silent, .answered(200, after: .seconds(2))])
        let status = try await phone.renew()
        XCTAssertEqual(status, 200)
        XCTAssertEqual(phone.sent, [.zero, .seconds(16)])
        XCTAssertEqual(phone.lost, 1)
    }

    /// The second and the third request have as much time as the first. A slow
    /// answer to them is used, also when it comes after the 30 seconds: it
    /// holds the new pair, and the token is spent.
    func testNoRequestHasFewerThanFifteenSeconds() async throws {
        let silent = Phone([.silent, .silent])
        await assertFails(silent, with: .timedOut)
        XCTAssertEqual(silent.took, [.seconds(15), .seconds(15)])

        let second = Phone([.silent, .answered(200, after: .seconds(14))])
        let answerToTheSecond = try await second.renew()
        XCTAssertEqual(answerToTheSecond, 200)
        XCTAssertEqual(second.sent, [.zero, .seconds(16)])
        XCTAssertEqual(second.took, [.seconds(15), .seconds(14)])

        let third = Phone([.failed(.networkConnectionLost), .silent, .answered(200, after: .seconds(14))])
        let answerToTheThird = try await third.renew()
        XCTAssertEqual(answerToTheThird, 200)
        XCTAssertEqual(third.sent, [.zero, .seconds(1), .seconds(24)])
        XCTAssertEqual(third.took, [.zero, .seconds(15), .seconds(14)])
    }

    /// No network, or a broken connection: three requests in all, the last one
    /// after a longer wait.
    func testAFailedNetworkIsAskedTwiceMore() async {
        let phone = Phone([.failed(.notConnectedToInternet), .failed(.notConnectedToInternet),
                           .failed(.notConnectedToInternet)])
        await assertFails(phone, with: .notConnectedToInternet)
        XCTAssertEqual(phone.sent, [.zero, .seconds(1), .seconds(10)])
        XCTAssertEqual(phone.lost, 2, "the last loss is noted by the caller")
    }

    /// The longer wait counts from the end of the second request, so a phone
    /// that has no network for a moment has that moment after a silent first
    /// request too. It is cut short before the last moment to send.
    func testTheThirdRequestWaitsLongerAfterASlowFirstOneToo() async {
        let failsAfter: [Duration] = [.zero, .seconds(6), .seconds(7)]
        for after in failsAfter {
            let phone = Phone([.silent, .failed(.notConnectedToInternet, after: after),
                               .failed(.notConnectedToInternet)])
            await assertFails(phone, with: .notConnectedToInternet)
            XCTAssertEqual(phone.sent, [.zero, .seconds(16), .seconds(24)])
        }
    }

    /// The connection breaks before it is secure, on a network that changes.
    /// The request before may have spent the token, so this one is a loss like
    /// any other.
    func testAConnectionThatIsNotSecuredIsALoss() async throws {
        let phone = Phone([.failed(.networkConnectionLost), .failed(.secureConnectionFailed),
                           .answered(200, after: .seconds(1))])
        let status = try await phone.renew()
        XCTAssertEqual(status, 200)
        XCTAssertEqual(phone.sent, [.zero, .seconds(1), .seconds(10)])
    }

    /// The system aborts the connection under a running request, and its bare
    /// error comes through, not a URLError. The next request goes out a second
    /// later, and its answer is the renewal's. Without any answer the last of
    /// these errors is passed on as it is.
    func testABareSystemErrorIsALoss() async throws {
        let bare: [any Error] = [POSIXError(.ECONNABORTED), POSIXError(.ECONNRESET), POSIXError(.ENOTCONN),
                                 NSError(domain: NSPOSIXErrorDomain, code: 53)]
        for error in bare {
            XCTAssertTrue(RenewalTries.isLost(error), "\(error)")
            let phone = Phone([Request(outcome: .failure(error), after: .seconds(2)),
                               .answered(200, after: .seconds(1))])
            let status = try await phone.renew()
            XCTAssertEqual(status, 200, "\(error)")
            XCTAssertEqual(phone.sent, [.zero, .seconds(3)], "\(error)")
            XCTAssertEqual(phone.lost, 1, "\(error)")
        }

        let aborted = Request(outcome: .failure(POSIXError(.ECONNABORTED)))
        let never = Phone([aborted, aborted, aborted])
        do {
            let answer = try await never.renew()
            XCTFail("answered: \(answer)")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ECONNABORTED)
        }
        XCTAssertEqual(never.sent, [.zero, .seconds(1), .seconds(10)])
    }

    // MARK: - When it does not

    /// Nothing goes out when the server may already take the token for stolen.
    func testNoRequestGoesOutAfterTheServersThirtySeconds() async {
        XCTAssertLessThan(RenewalTries.lastSend, .seconds(30))
        // The app's seconds run slow: the second request is late, but in time.
        let slow = Phone([.silent, .silent])
        slow.second = .milliseconds(1_400)
        await assertFails(slow, with: .timedOut)
        XCTAssertEqual(slow.sent, [.zero, .seconds(22)])
        // Too slow: the first request ends when it is too late for another one.
        let late = Phone([.silent])
        late.second = .seconds(2)
        await assertFails(late, with: .timedOut)
        XCTAssertEqual(late.sent, [.zero])
        XCTAssertEqual(late.lost, 0, "nothing follows this loss")
        // The second one ends too late for a third.
        let second = Phone([.silent, .failed(.networkConnectionLost, after: .seconds(8))])
        await assertFails(second, with: .networkConnectionLost)
        XCTAssertEqual(second.sent, [.zero, .seconds(16)])
    }

    func testTheWaitEndsBeforeTheLastMomentToSend() {
        XCTAssertEqual(RenewalTries.wait(.seconds(1), at: .seconds(15)), .seconds(1))
        XCTAssertEqual(RenewalTries.wait(.seconds(9), at: .seconds(1)), .seconds(9))
        XCTAssertEqual(RenewalTries.wait(.seconds(9), at: .seconds(20)), .seconds(4))
        XCTAssertEqual(RenewalTries.wait(.seconds(9), at: .seconds(23)), .seconds(1))
        XCTAssertNil(RenewalTries.wait(.seconds(1), at: .milliseconds(23_001)))
        XCTAssertNil(RenewalTries.wait(.seconds(1), at: .seconds(300)))
    }

    /// Whatever the server says, its answer is the renewal's, and what it means
    /// is decided elsewhere (`RefreshAnswer`).
    func testAnAnswerIsNeverAskedForAgain() async throws {
        for status in [200, 401, 403, 426, 429, 500, 502, 503, 504] {
            let phone = Phone([.answered(status, after: .seconds(1))])
            let answer = try await phone.renew()
            XCTAssertEqual(answer, status)
            XCTAssertEqual(phone.sent, [.zero], "\(status)")
            XCTAssertEqual(phone.lost, 0, "\(status)")
        }
    }

    /// A failed certificate check, or no error of the network, also one with
    /// the number of a system error: also after an earlier request that got no
    /// answer.
    func testAnotherErrorEndsIt() async {
        struct Unreadable: Error {}
        let errors: [any Error] = [URLError(.cancelled), URLError(.serverCertificateUntrusted),
                                   URLError(.serverCertificateHasUnknownRoot), CancellationError(), Unreadable(),
                                   NSError(domain: NSCocoaErrorDomain, code: 53)]
        let before: [[Request]] = [[], [.failed(.networkConnectionLost)]]
        for error in errors {
            XCTAssertFalse(RenewalTries.isLost(error), "\(error)")
            for earlier in before {
                let phone = Phone(earlier + [Request(outcome: .failure(error))])
                do {
                    _ = try await phone.renew()
                    XCTFail("\(error): no error")
                } catch {
                    XCTAssertEqual(phone.sent.count, earlier.count + 1)
                }
            }
        }
    }

    /// A sign-out has begun, or another session is stored.
    func testNothingIsAskedForASessionThatIsGone() async {
        let phone = Phone([.silent])
        phone.isOurs = false
        await assertFails(phone, with: .timedOut)
        XCTAssertEqual(phone.sent, [.zero])
    }

    /// The phone suspends the app in the pause or during the request. When it
    /// runs again the time is over: the next request asks, or the app coming to
    /// the foreground.
    func testNothingIsAskedAfterALongSuspension() async {
        let phone = Phone([.silent])
        phone.asleepFor = .seconds(60)
        await assertFails(phone, with: .timedOut)
        XCTAssertEqual(phone.sent, [.zero])
        let during = Phone([.failed(.networkConnectionLost, after: .seconds(1))])
        during.second = .seconds(60)
        await assertFails(during, with: .networkConnectionLost)
        XCTAssertEqual(during.sent, [.zero])
    }

    /// The clock of the app itself: the time goes on, and a pause is one.
    func testTheAppsClockRuns() async throws {
        let tries = RenewalTries.startingNow()
        try await tries.pause(.milliseconds(20))
        XCTAssertGreaterThanOrEqual(tries.elapsed(), .milliseconds(20))
        XCTAssertLessThan(tries.elapsed(), .seconds(20))
    }

    // MARK: - It stays one renewal, and who is signed out by it

    /// The server of one renewal: what it says to each request. Nil: the answer
    /// is lost.
    private actor Wire {
        private var answers: [Int?]
        private var speaks: Bool
        private(set) var requests = 0

        init(_ answers: [Int?], speaks: Bool = true) {
            self.answers = answers
            self.speaks = speaks
        }

        func send() async throws -> Int {
            requests += 1
            while !speaks { try await Task.sleep(for: .milliseconds(1)) }
            guard let status = answers.removeFirst() else { throw URLError(.networkConnectionLost) }
            return status
        }

        func speak() {
            speaks = true
        }
    }

    /// `APIError.unauthorized`, the one error that signs out.
    private struct SignedOut: Error {}
    /// `APIError.httpError`: the session is kept.
    private struct Kept: Error {
        let status: Int
    }

    /// What `APIClient.refreshTokens()` does with the token "token", with the
    /// app's own coordinator, tries, reading of the answer and record of the
    /// dead token. APIClient cannot be compiled into this bundle; that it does
    /// the same is held at the end.
    private func renewal(over wire: Wire, _ coordinator: RefreshCoordinator,
                         _ dead: DeadRefreshToken) -> @Sendable () async throws -> Void {
        return {
            let status: Int
            do {
                status = try await RenewalTries(elapsed: { .zero }, pause: { _ in }).answer(
                    ask: { try await wire.send() },
                    lost: { await coordinator.backOff(serverWait: nil) },
                    mayAskAgain: { await !coordinator.signingOut })
            } catch {
                await coordinator.backOff(serverWait: nil)
                throw error
            }
            switch RefreshAnswer.classify(status: status, retryAfterHeader: nil) {
            case .rotated:
                await coordinator.reset()
                dead.forget()
            case .dead:
                let afterAnOpenRenewal = await coordinator.holdOff.retryOwed
                await coordinator.reset()
                dead.record("token", afterAnOpenRenewal: afterAnOpenRenewal)
                throw SignedOut()
            case .refused, .rateLimited, .unavailable:
                await coordinator.backOff(serverWait: nil)
                throw Kept(status: status)
            }
        }
    }

    /// The renewal fails with an error that signs nobody out, no token counts
    /// as dead, and the same token is presented again later.
    private func assertNobodyIsSignedOut(after answers: [Int?], line: UInt = #line,
                                         _ expected: (any Error) -> Bool) async {
        let coordinator = RefreshCoordinator(heldError: { Kept(status: $0) })
        let wire = Wire(answers)
        let dead = DeadRefreshToken()
        do {
            try await coordinator.refresh(renewal(over: wire, coordinator, dead))
            XCTFail("renewed without a pair", line: line)
        } catch {
            XCTAssertFalse(error is SignedOut, "signed out", line: line)
            XCTAssertTrue(expected(error), "\(error)", line: line)
        }
        let requests = await wire.requests
        XCTAssertEqual(requests, answers.count, line: line)
        // A recorded token would let a sign-out spare any other one.
        XCTAssertTrue(dead.mayEndSession(stored: "another token"), "a token counts as dead", line: line)
        XCTAssertFalse(dead.endedInDoubt(stored: "token"), line: line)
        let holdOff = await coordinator.holdOff
        XCTAssertTrue(holdOff.retryOwed, "the token is not presented again", line: line)
        XCTAssertEqual(holdOff.heldStatus, 503, line: line)
    }

    /// The first answer is lost, and the second request meets the first one at
    /// the server, which asks the app to wait (503).
    func testALostAnswerAndThenAWaitSignNobodyOut() async {
        await assertNobodyIsSignedOut(after: [nil, 503]) { ($0 as? Kept)?.status == 503 }
        await assertNobodyIsSignedOut(after: [nil, nil, 503]) { ($0 as? Kept)?.status == 503 }
        await assertNobodyIsSignedOut(after: [503]) { ($0 as? Kept)?.status == 503 }
    }

    func testNoAnswerAtAllSignsNobodyOut() async {
        await assertNobodyIsSignedOut(after: [nil, nil, nil]) { ($0 as? URLError)?.code == .networkConnectionLost }
    }

    /// Two callers wait for the renewal whose first answer is lost. The second
    /// request is refused: the token was spent by the first. Both hear of it
    /// once, two requests went out in all, and the 401 counts as one that says
    /// nothing about the account: that is what keeps the account number.
    func testARefusalAfterALostAnswerEndsInDoubtForEveryCaller() async throws {
        let coordinator = RefreshCoordinator(heldError: { Kept(status: $0) })
        let wire = Wire([nil, 401], speaks: false)
        let dead = DeadRefreshToken()
        let work = renewal(over: wire, coordinator, dead)
        let first = Task { try await coordinator.refresh(work) }
        while await wire.requests == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let second = Task { try await coordinator.refresh(work) }
        while await coordinator.joined == 0 { try await Task.sleep(for: .milliseconds(1)) }
        await wire.speak()
        for caller in [first, second] {
            do {
                try await caller.value
                XCTFail("the refusal was not passed on")
            } catch is SignedOut {
                // both hear of the one refusal
            }
        }
        let requests = await wire.requests
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(dead.mayEndSession(stored: "token"))
        XCTAssertTrue(dead.endedInDoubt(stored: "token"), "the number would be forgotten")
    }

    // MARK: - The app's half (APIClient and AuthViewModel cannot be compiled into this bundle)

    /// The code of a file without its comments, on one line.
    private func code(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func testTheAppAsksThroughTheTries() throws {
        let api = try code("iosApp/Services/APIClient.swift")
        for part in [
            "answer = try await RenewalTries.startingNow().answer( ask: { try await rawRefreshRequest(body: body) },",
            // Noted, so that a 401 to the next try is in doubt.
            "lost: { await refreshActor.backOff(serverWait: nil) startOnANewConnection() },",
            "return !signingOut && generation == generationAtStart && keychain.refreshToken == refresh",
        ] {
            XCTAssertTrue(api.contains(part), "missing: \(part)")
        }
        XCTAssertEqual(api.components(separatedBy: "rawRefreshRequest(").count - 1, 2, "its declaration and the one use")
    }

    /// No answer and a 503 pass their own error on, and only the error of a
    /// refusal ends a session.
    func testTheAppSignsOutOnlyOnARefusal() throws {
        let api = try code("iosApp/Services/APIClient.swift")
        for part in [
            "} catch { await refreshActor.backOff(serverWait: nil) throw error } let (data, http) = answer",
            "case .unavailable(let retryAfter): await refreshActor.backOff(serverWait: retryAfter) throw APIError.httpError(http.statusCode) }",
        ] {
            XCTAssertTrue(api.contains(part), "missing: \(part)")
        }
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        XCTAssertTrue(auth.contains(
            "func logoutIfUnauthorized(_ error: Error) -> Bool { guard case APIError.unauthorized = error else { return false }"))
    }
}
