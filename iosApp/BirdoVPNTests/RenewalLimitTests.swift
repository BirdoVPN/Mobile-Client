import XCTest

/// The total time one request of a session renewal may take (`RenewalLimit`):
/// 15 seconds and not fewer, so that a slow answer is still used, and early
/// enough for a second request to go out inside the 30 seconds in which the
/// server does not take a spent refresh token for a theft.
final class RenewalLimitTests: XCTestCase {
    private actor Count {
        private(set) var value = 0

        func bump() {
            value += 1
        }
    }

    func testAnAnswerIsPassedOnAtOnce() async throws {
        let started = ContinuousClock.now
        let answer = try await RenewalLimit.within(RenewalLimit.seconds, ask: { 42 })
        XCTAssertEqual(answer, 42)
        XCTAssertLessThan(started.duration(to: ContinuousClock.now), .seconds(10), "it waited the limit out")
    }

    /// A request nobody answers. It is cancelled, and it has ended before the
    /// caller hears of it: the next one never runs beside it.
    func testARequestWithoutAnAnswerEndsAtTheLimit() async throws {
        let seconds = Count()
        let ended = Count()
        do {
            _ = try await RenewalLimit.within(RenewalLimit.seconds, ask: { () async throws -> Int in
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    await ended.bump()
                    throw URLError(.cancelled)
                }
                return 1
            }, second: { await seconds.bump() })
            XCTFail("a request without an answer ran on")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
            XCTAssertEqual(error.localizedDescription, "The request timed out.", "a screen shows these words")
        }
        let counted = await seconds.value
        XCTAssertEqual(counted, 15, "a request of a renewal has 15 seconds, and not fewer")
        let stopped = await ended.value
        XCTAssertEqual(stopped, 1, "the request still runs")
    }

    /// Slow is not lost: the fourteenth second is as good as the first.
    func testASlowAnswerInsideTheLimitIsKept() async throws {
        let seconds = Count()
        let answer = try await RenewalLimit.within(RenewalLimit.seconds, ask: { () async throws -> Int in
            while await seconds.value < 14 { try await Task.sleep(for: .milliseconds(1)) }
            return 7
        }, second: {
            await seconds.bump()
            if await seconds.value == 14 { try await Task.sleep(for: .seconds(60)) }
        })
        XCTAssertEqual(answer, 7)
    }

    /// The count is over, and the answer comes in before the request has
    /// stopped. It holds the new pair: it is not thrown away.
    func testAnAnswerInTheLastMomentIsKept() async throws {
        let answer = try await RenewalLimit.within(RenewalLimit.seconds, ask: { () async throws -> Int in
            while !Task.isCancelled { await Task.yield() }
            return 9
        }, second: {})
        XCTAssertEqual(answer, 9)
    }

    /// No network, a broken connection, a failed certificate check: passed on
    /// as it is, and at once.
    func testTheRequestsOwnErrorIsPassedOn() async throws {
        for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .cancelled] {
            let failure = URLError(code)
            do {
                _ = try await RenewalLimit.within(RenewalLimit.seconds, ask: { () async throws -> Int in
                    throw failure
                }, second: { try await Task.sleep(for: .seconds(60)) })
                XCTFail("\(code): no error")
            } catch let error as URLError {
                XCTAssertEqual(error.code, code)
            }
        }
    }

    /// Without a clock of the test: the seconds are seconds.
    func testTheSecondsAreSeconds() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await RenewalLimit.within(1, ask: { () async throws -> Int in
                try await Task.sleep(for: .seconds(60))
                return 1
            })
            XCTFail("no limit")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        let took = started.duration(to: ContinuousClock.now)
        XCTAssertGreaterThanOrEqual(took, .milliseconds(900))
        XCTAssertLessThan(took, .seconds(20))
    }

    /// The app's half: every request of a renewal goes this way, and it has the
    /// whole limit, whichever try it is.
    /// APIClient cannot be compiled into this bundle.
    func testTheAppsRenewalIsSentInsideTheLimit() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("iosApp/Services/APIClient.swift"), encoding: .utf8)
        let api = SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
        XCTAssertEqual(api.components(separatedBy: "\"/auth/refresh\"").count - 1, 1, "another renewal request")
        let from = try XCTUnwrap(api.range(of: "private func rawRefreshRequest("))
        let to = try XCTUnwrap(api.range(of: "\n    }\n", range: from.upperBound..<api.endIndex))
        let request = api[from.lowerBound..<to.lowerBound]
        XCTAssertEqual(request.components(separatedBy: "session.data(").count - 1, 1)
        let limit = try XCTUnwrap(request.range(of: "RenewalLimit.within(RenewalLimit.seconds, ask: {"))
        let send = try XCTUnwrap(request.range(of: "try await session.data(for: renewal)"))
        XCTAssertLessThan(limit.lowerBound, send.lowerBound, "sent without the whole limit")
    }
}
