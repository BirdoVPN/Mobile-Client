import XCTest

/// The time iOS lends the app while it stops the tunnel and dials it again:
/// kept until the dial is over, and given back once on every way out.
@MainActor
final class BackgroundTimeTests: XCTestCase {
    /// iOS and the app's dial, as far as the time is concerned.
    @MainActor
    private final class Phone {
        /// What each look finds: the dial under way or not. After the last
        /// entry it stays as that one says.
        var dial: [Bool] = [true]
        var grantsTime = true
        /// iOS wants the time back during this look.
        var expiresAt: Int?
        private(set) var looks = 0
        private(set) var asked = 0
        private(set) var givenBack: [Int] = []
        private var expired: (@MainActor () -> Void)?

        func redial() async {
            let time = BackgroundTime(begin: { expired in
                self.asked += 1
                self.expired = expired
                return self.grantsTime ? 7 : nil
            }, end: { self.givenBack.append($0) })
            XCTAssertEqual(givenBack, [], "given back before the dial")
            await time.hold(while: { self.dial[min(self.looks, self.dial.count) - 1] },
                            pause: { self.look() })
            // Every way out is one: nothing gives it back a second time.
            time.giveBack()
            expired?()
        }

        private func look() {
            looks += 1
            if looks == expiresAt { expired?() }
        }
    }

    func testItIsKeptUntilTheNewTunnelIsUp() async {
        let phone = Phone()
        phone.dial = [true, true, true, true, true, false]
        await phone.redial()
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.givenBack, [7])
        XCTAssertEqual(phone.looks, 5 + BackgroundTime.quietLooks, "the kill switch's save follows the first bytes")
    }

    /// The server refuses at once: nothing is left to wait for.
    func testItIsGivenBackWhenTheDialFails() async {
        let phone = Phone()
        phone.dial = [true, false]
        await phone.redial()
        XCTAssertEqual(phone.givenBack, [7])
        XCTAssertEqual(phone.looks, 1 + BackgroundTime.quietLooks)
    }

    func testOneQuietLookIsNotTheEnd() async {
        let phone = Phone()
        phone.dial = [true, false, true, true, false]
        await phone.redial()
        XCTAssertEqual(phone.givenBack, [7])
        XCTAssertEqual(phone.looks, 4 + BackgroundTime.quietLooks)
    }

    /// iOS ends an app that does not give the time back when it is told to.
    func testItIsGivenBackWhenIOSWantsIt() async {
        let phone = Phone()
        phone.expiresAt = 4
        await phone.redial()
        XCTAssertEqual(phone.givenBack, [7])
        XCTAssertEqual(phone.looks, 4, "no look after the time is gone")
    }

    /// A dial that never says that it is over, below the about 30 seconds iOS
    /// grants.
    func testItIsNeverKeptForLongerThanTheLimit() async {
        let phone = Phone()
        await phone.redial()
        XCTAssertEqual(phone.givenBack, [7])
        XCTAssertEqual(phone.looks, BackgroundTime.limit)
        XCTAssertLessThan(BackgroundTime.limit, 30)
    }

    func testNoTimeIsNothingToGiveBack() async {
        let phone = Phone()
        phone.grantsTime = false
        await phone.redial()
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.givenBack, [])
        XCTAssertEqual(phone.looks, 0)
    }

    // MARK: - A renewal of the session

    /// iOS, as far as the time of a renewal is concerned.
    @MainActor
    private final class Lender {
        var grantsTime = true
        private(set) var asked = 0
        private(set) var givenBack: [Int] = []
        private(set) var stored = 0
        private var expired: (@MainActor () -> Void)?

        func during(_ work: @escaping @Sendable () async throws -> Void) async throws {
            try await BackgroundTime.during(begin: { expired in
                self.asked += 1
                self.expired = expired
                return self.grantsTime ? 7 : nil
            }, end: { self.givenBack.append($0) }, work)
        }

        func wantsItBack() {
            expired?()
        }

        func storePair() {
            stored += 1
        }
    }

    private struct NoAnswer: Error {}

    /// The coordinator as APIClient sets it up, with `phone` in place of iOS.
    private func renewals(on phone: Lender) -> RefreshCoordinator {
        RefreshCoordinator(heldError: { _ in NoAnswer() }, lent: { try await phone.during($0) })
    }

    /// Asked for before the request goes out, and kept until the pair is stored.
    func testARenewalHasTheTimeUntilItsPairIsStored() async throws {
        let phone = Lender()
        try await renewals(on: phone).refresh {
            let asked = await phone.asked
            XCTAssertEqual(asked, 1, "sent without the time")
            await phone.storePair()
            let givenBack = await phone.givenBack
            XCTAssertEqual(givenBack, [], "given back before the pair is stored")
        }
        XCTAssertEqual(phone.stored, 1)
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.givenBack, [7])
    }

    func testTheTimeIsGivenBackWhenTheRenewalFails() async {
        let phone = Lender()
        do {
            try await renewals(on: phone).refresh { throw NoAnswer() }
            XCTFail("the failure was not passed on")
        } catch {
            XCTAssertTrue(error is NoAnswer)
        }
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.givenBack, [7])
    }

    /// Given back at once, and not a second time at the renewal's end. The
    /// renewal itself goes on while the app still runs.
    func testTheTimeOfARenewalIsGivenBackWhenIOSWantsIt() async throws {
        let phone = Lender()
        try await renewals(on: phone).refresh {
            await phone.wantsItBack()
            let givenBack = await phone.givenBack
            XCTAssertEqual(givenBack, [7], "iOS ends an app that keeps the time")
            await phone.storePair()
        }
        XCTAssertEqual(phone.stored, 1)
        XCTAssertEqual(phone.givenBack, [7])
    }

    /// One renewal, one grant, however many wait for it. One that is not sent
    /// asks for nothing.
    func testOnlyARenewalThatIsSentAsks() async throws {
        let phone = Lender()
        let coordinator = renewals(on: phone)
        let first = Task {
            try await coordinator.refresh {
                while await coordinator.joined == 0 { try await Task.sleep(for: .milliseconds(1)) }
            }
        }
        while phone.asked == 0 { try await Task.sleep(for: .milliseconds(1)) }
        try await coordinator.refresh { XCTFail("a second renewal beside the first") }
        try await first.value
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.givenBack, [7])

        await coordinator.hold(for: 60)
        _ = try? await coordinator.refresh { XCTFail("sent while it is held") }
        await coordinator.beginSignOut()
        _ = try? await coordinator.refresh { XCTFail("sent during a sign-out") }
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.givenBack, [7])
    }

    /// iOS gives no time, or it is a Mac, which has none to give: the renewal
    /// runs all the same.
    func testWithoutTheTimeARenewalStillRuns() async throws {
        let phone = Lender()
        phone.grantsTime = false
        try await renewals(on: phone).refresh { await phone.storePair() }
        XCTAssertEqual(phone.stored, 1)
        XCTAssertEqual(phone.givenBack, [])
    }

    /// The app's half: its one coordinator, through which every renewal goes
    /// (SignOutRevocationTests), asks iOS.
    func testTheAppsRenewalAsksIOS() throws {
        let api = try code("iosApp/Services/APIClient.swift")
        XCTAssertTrue(api.contains("lent: { try await SystemBackgroundTime.during($0) })"))
        let platform = try code("iosApp/Platform/PlatformCompat.swift")
        XCTAssertTrue(platform.contains("try await BackgroundTime.during(begin: begin, end: end, work)"))
    }

    // MARK: - The app's half of the dial

    /// A source file of the app without its comments.
    private func code(_ path: String) throws -> String {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// Only the app dials again after a stop of its own. So each of those stops
    /// asks for the time first, a new one too.
    func testEveryStopForARedialAsksFirst() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let stops = vm.components(separatedBy: "isTearingDownForRedial = true").dropFirst()
        XCTAssertEqual(stops.count, 5)
        for after in stops {
            let ask = try XCTUnwrap(after.range(of: "keepRunningUntilRedialled()"))
            let stop = try XCTUnwrap(after.range(of: "vpnManager.disconnect()"))
            XCTAssertLessThan(ask.lowerBound, stop.lowerBound, "stopped without the time to dial again")
        }
    }

    /// Every dial asks iOS for the time to finish, a first one too.
    func testEveryDialAsksForTheTime() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertEqual(vm.components(separatedBy: "let dial = beginDial()").count - 1, 2, "Connect and Multi-Hop")
        let begin = try XCTUnwrap(vm.components(separatedBy: "private func beginDial() -> Dial {").dropFirst().first)
        let ask = try XCTUnwrap(begin.range(of: "keepRunningUntilRedialled()"))
        let dial = try XCTUnwrap(begin.range(of: "return Dial("))
        XCTAssertLessThan(ask.lowerBound, dial.lowerBound)
    }

    /// The app's half: iOS's two calls, and what counts as under way.
    func testTheAppAsksIOSAndWaitsForTheWholeDial() throws {
        let platform = try code("iosApp/Platform/PlatformCompat.swift")
        XCTAssertTrue(platform.contains("UIApplication.shared.beginBackgroundTask(withName: \"vpn-redial\") { expired() }"))
        XCTAssertTrue(platform.contains("return id == .invalid ? nil : id.rawValue"))
        XCTAssertTrue(platform.contains("UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: grant))"))
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertTrue(vm.contains("BackgroundTime(begin: SystemBackgroundTime.begin, end: SystemBackgroundTime.end)"))
        XCTAssertTrue(vm.contains("await time.hold(while: { [weak self] in self?.isRedialling ?? false },"))
        // Until the first bytes, not only until the system says connected.
        XCTAssertTrue(vm.contains(
            "isTearingDownForRedial || isConnecting || relayRecovery != nil || tunnelPhase == .connecting"))
    }
}
