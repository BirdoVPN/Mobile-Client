import NetworkExtension
import XCTest

/// The second try to save a change of the VPN profile, run against a stand-in
/// for iOS that refuses a save when its copy was changed since the app loaded it.
final class ProfileSaveTests: XCTestCase {

    private struct Copy: Equatable {
        /// Counts the changes of the system's copy.
        var number = 1
        var dialsAgain = false
        var server = "old"
        /// Something else that somebody changed outside the app.
        var outside = ""
    }

    /// The system's copy and the app's. Every answer waits until the test lets
    /// it go (`step`), so that something can happen before it.
    private final class Phone: @unchecked Sendable {
        var system = Copy()
        var app = Copy()
        /// iOS refuses every save.
        var refusesAll = false
        /// There is no profile to load.
        var isGone = false
        var saves = 0, loads = 0
        var ends: [Bool] = []
        let edits = ProfileEdits()
        private var answers: [() -> Void] = []

        func changeInSettings(_ what: String) {
            system.number += 1
            system.outside = what
        }

        /// The app sets the rule, as `VPNManager.applyKillSwitchFlag` does.
        func arm() {
            let edit = edits.begin(rule: true)
            ProfileSave.run(change: { self.save(dialsAgain: true, $0) }, reload: { self.load($0) },
                            isWanted: { self.edits.isLatest(edit) }, done: { self.ends.append($0) })
        }

        /// The app's Disconnect: it saves once.
        func disconnect() {
            edits.begin(rule: false)
            save(dialsAgain: false) { _ in }
        }

        private func save(dialsAgain: Bool, _ answer: @escaping @Sendable (Bool) -> Void) {
            saves += 1
            app.dialsAgain = dialsAgain
            let isTaken = !refusesAll && app.number == system.number
            if isTaken {
                app.number += 1
                system = app
            }
            answers.append { answer(isTaken) }
        }

        private func load(_ answer: @escaping @Sendable (Bool) -> Void) {
            loads += 1
            let copy = isGone ? nil : system
            answers.append {
                if let copy { self.app = copy }
                // As `VPNManager.keepRuleOff`.
                if self.edits.isRuleOff { self.app.dialsAgain = false }
                answer(copy != nil)
            }
        }

        func step() { if !answers.isEmpty { answers.removeFirst()() } }
        func finish() { while !answers.isEmpty { step() } }
    }

    func testASaveThatIsTakenIsMadeOnce() {
        let phone = Phone()
        phone.arm()
        XCTAssertEqual(phone.saves, 1, "the change is made at once")
        phone.finish()
        XCTAssertTrue(phone.system.dialsAgain)
        XCTAssertEqual([phone.saves, phone.loads], [1, 0])
        XCTAssertEqual(phone.ends, [true])
    }

    /// A change in the settings of the device, and the app still has the copy
    /// from before: the rule comes onto the new copy, and the change stays.
    func testAnOutdatedCopyIsLoadedAndTheRuleIsSavedOnIt() {
        let phone = Phone()
        phone.changeInSettings("another change")
        phone.arm()
        phone.finish()
        XCTAssertTrue(phone.system.dialsAgain, "the session goes on without its rule")
        XCTAssertEqual(phone.system.outside, "another change")
        XCTAssertEqual([phone.saves, phone.loads], [2, 1])
        XCTAssertEqual(phone.ends, [true])
    }

    func testThereIsNoThirdTry() {
        let phone = Phone()
        phone.refusesAll = true
        phone.arm()
        phone.finish()
        XCTAssertEqual([phone.saves, phone.loads], [2, 1])
        XCTAssertEqual(phone.ends, [false], "the end is told once")
    }

    func testAProfileThatIsGoneIsNotSaved() {
        let phone = Phone()
        phone.changeInSettings("deleted")
        phone.isGone = true
        phone.arm()
        phone.finish()
        XCTAssertEqual([phone.saves, phone.loads], [1, 1])
        XCTAssertEqual(phone.ends, [false])
    }

    /// A Disconnect at any moment of the two tries: the rule does not come back.
    func testAfterADisconnectTheRuleIsNotSavedAgain() {
        for moment in 0...1 {
            let phone = Phone()
            phone.changeInSettings("another change")
            phone.arm()
            for _ in 0..<moment { phone.step() }
            phone.disconnect()
            phone.finish()
            XCTAssertFalse(phone.system.dialsAgain, "Disconnect after \(moment) answers, and iOS dials again")
            XCTAssertEqual(phone.saves, 2, "after \(moment) answers")
            XCTAssertEqual(phone.loads, moment, "after \(moment) answers")
            XCTAssertEqual(phone.ends, [false], "after \(moment) answers")
        }
    }

    /// The copy that was loaded has the rule from before. After a Disconnect the
    /// app does not keep it: its next save would bring the rule back.
    func testACopyLoadedOverADisconnectLosesItsRule() {
        let phone = Phone()
        phone.system.dialsAgain = true
        phone.changeInSettings("another change")
        phone.arm()
        phone.step()
        XCTAssertEqual(phone.loads, 1)
        phone.disconnect()
        phone.finish()
        XCTAssertFalse(phone.app.dialsAgain)
        XCTAssertEqual(phone.app.outside, "another change", "nothing was loaded")
    }

    func testTheRuleIsOffFromTheChangeThatTakesItOffToTheNextThatSetsIt() {
        let edits = ProfileEdits()
        XCTAssertFalse(edits.isRuleOff, "the app has changed nothing yet: the system's copy counts")
        edits.begin(rule: false)
        XCTAssertTrue(edits.isRuleOff)
        edits.begin()
        XCTAssertTrue(edits.isRuleOff, "a change that leaves the rule as it is")
        edits.begin(rule: true)
        XCTAssertFalse(edits.isRuleOff)
        edits.begin()
        XCTAssertFalse(edits.isRuleOff)
    }

    func testOnlyTheLatestChangeIsTheLatest() {
        let edits = ProfileEdits()
        let first = edits.begin()
        XCTAssertTrue(edits.isLatest(first))
        let second = edits.begin()
        XCTAssertFalse(edits.isLatest(first))
        XCTAssertTrue(edits.isLatest(second))
        DispatchQueue.concurrentPerform(iterations: 100) { _ in edits.begin() }
        XCTAssertTrue(edits.isLatest(second + 100))
    }

    // MARK: - A dial, and a new server

    private struct Refused: Error, Equatable {
        let save: Int
    }

    /// iOS for a caller that waits for each answer.
    private final class Dialling {
        var system = Copy()
        var app = Copy()
        /// iOS refuses every save, in these words.
        var refusal: ((Int) -> Error)?
        /// There is no profile to load.
        var isGone = false
        /// The user ends the dial while iOS works on this answer.
        var endsAt = Int.max
        var saves = 0, loads = 0

        /// Saves as `VPNManager.connect` does: a new server, and no rule.
        func dial() async throws {
            try await ProfileSave.run(change: { try self.save() }, reload: { try self.load() },
                                      helps: ProfileSave.canHelp,
                                      isWanted: { self.saves + self.loads < self.endsAt })
        }

        private func save() throws {
            saves += 1
            app.dialsAgain = false
            app.server = "new"
            if let refusal { throw refusal(saves) }
            guard app.number == system.number else { throw Refused(save: saves) }
            app.number += 1
            system = app
        }

        private func load() throws {
            loads += 1
            if isGone { throw CancellationError() }
            app = system
        }

        /// The dial's refusal, nil when it went through.
        func refused() async -> Error? {
            do {
                try await dial()
                return nil
            } catch {
                return error
            }
        }
    }

    func testADialWhoseSaveIsTakenSavesOnce() async throws {
        let phone = Dialling()
        try await phone.dial()
        XCTAssertEqual(phone.system.server, "new")
        XCTAssertEqual([phone.saves, phone.loads], [1, 0])
    }

    /// The profile was changed outside the app since the app loaded it. The dial
    /// goes through at the first tap, and what it sets counts, not that copy.
    func testADialGoesThroughWithAnOutdatedCopy() async throws {
        let phone = Dialling()
        phone.system = Copy(number: 2, dialsAgain: true, server: "old", outside: "another change")
        try await phone.dial()
        XCTAssertEqual(phone.system, Copy(number: 3, dialsAgain: false, server: "new", outside: "another change"))
        XCTAssertEqual([phone.saves, phone.loads], [2, 1])
    }

    func testADialHasNoThirdTry() async {
        let phone = Dialling()
        phone.refusal = { Refused(save: $0) }
        let refused = await phone.refused()
        XCTAssertEqual(refused as? Refused, Refused(save: 2))
        XCTAssertEqual([phone.saves, phone.loads], [2, 1])
        XCTAssertEqual(phone.system, Copy(), "the profile from before is still there")
    }

    func testADialWithoutAProfileToLoadEndsWithItsRefusal() async {
        let phone = Dialling()
        phone.system.number = 2
        phone.isGone = true
        let refused = await phone.refused()
        XCTAssertEqual(refused as? Refused, Refused(save: 1))
        XCTAssertEqual([phone.saves, phone.loads], [1, 1])
    }

    /// Ended while iOS refused the save, and while it loaded its copy.
    func testADialThatHasEndedIsNotSavedAgain() async {
        for answer in 1...2 {
            let phone = Dialling()
            phone.system.number = 2
            phone.endsAt = answer
            let refused = await phone.refused()
            XCTAssertEqual(refused as? Refused, Refused(save: 1), "ended at answer \(answer)")
            XCTAssertEqual([phone.saves, phone.loads], [1, answer - 1], "ended at answer \(answer)")
            XCTAssertEqual(phone.system.server, "old", "ended at answer \(answer)")
        }
    }

    /// The user does not allow the VPN: iOS is not made to ask again.
    func testANoOfTheUserIsNotAskedAgain() async {
        let phone = Dialling()
        phone.refusal = { _ in NEVPNError(.configurationReadWriteFailed) }
        let refused = await phone.refused()
        XCTAssertEqual((refused as? NEVPNError)?.code, .configurationReadWriteFailed)
        XCTAssertEqual([phone.saves, phone.loads], [1, 0])

        let others: [NEVPNError.Code] = [.configurationInvalid, .configurationDisabled, .connectionFailed,
                                         .configurationStale, .configurationUnknown]
        for code in others {
            XCTAssertTrue(ProfileSave.canHelp(NEVPNError(code)), "code \(code.rawValue)")
        }
        XCTAssertTrue(ProfileSave.canHelp(NSError(domain: "another", code: 5)))
    }

    // MARK: - Where it is wired

    /// VPNManager without its comments (SwiftSourceScan), LF only.
    private func managerCode() throws -> String {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: iosRoot.appendingPathComponent("iosApp/Services/VPNManager.swift"), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// The method that begins with `start`, to its closing brace.
    private func body(_ start: String, in text: String) throws -> String {
        let a = try XCTUnwrap(text.range(of: start), start)
        let b = try XCTUnwrap(text.range(of: "\n    }\n", range: a.upperBound..<text.endIndex), start)
        return String(text[a.lowerBound..<b.upperBound])
    }

    private func assertInOrder(_ parts: [String], in text: String, file: StaticString = #filePath, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("missing, or out of order: \(part)", file: file, line: line)
            }
            from = found.upperBound
        }
    }

    func testTheKillSwitchIsSavedThisWay() throws {
        let manager = try managerCode()
        assertInOrder(["let edit = profileEdits.begin(rule: enabled)", "ProfileSave.run(",
                       "change: { [weak self] saved in self?.saveKillSwitchFlag(enabled, saved) },",
                       "self?.manager?.loadFromPreferences { [weak self] error in", "DispatchQueue.main.async {",
                       "self?.keepRuleOff()", "loaded(isLoaded)",
                       "isWanted: { [weak self] in self?.profileEdits.isLatest(edit) ?? false },"],
                      in: try body("func applyKillSwitchFlag(", in: manager))
        XCTAssertTrue(try body("private func saveKillSwitchFlag(", in: manager).contains("saved(error == nil)"))
        assertInOrder(["guard profileEdits.isRuleOff, let mgr = manager else { return }",
                       "mgr.onDemandRules = nil", "mgr.isOnDemandEnabled = false"],
                      in: try body("private func keepRuleOff() {", in: manager))
    }

    /// Each other change of the profile that belongs to a session counts as a
    /// later one, from before it is made.
    func testEveryOtherChangeEndsTheSecondTry() throws {
        let manager = try managerCode()
        for (change, steps) in [
            ("func connect(config:",
             ["profileEdits.begin(rule: false)", "mgr.protocolConfiguration = proto", "try await Self.save(mgr)"]),
            ("private func applyLiveProfile(",
             ["profileEdits.begin()", "proto.providerConfiguration = persisted", "try await Self.save(mgr)"]),
            ("func disconnect() {",
             ["profileEdits.begin(rule: false)", "mgr.isOnDemandEnabled = false", "mgr.saveToPreferences {"]),
            ("func failOpenAndStop() -> Bool {",
             ["profileEdits.begin(rule: false)", "Self.applyKillSwitchFlags(", "mgr.saveToPreferences {"]),
        ] {
            assertInOrder(steps, in: try body(change, in: manager))
        }
    }

    /// All that a dial sets on the profile is set before each of its saves. The
    /// keys go, and the start is given up, only when both have been refused.
    func testADialIsSavedThisWay() throws {
        let connect = try body("func connect(config:", in: try managerCode())
        let sets = ["mgr.protocolConfiguration = proto", "mgr.isEnabled = true", "mgr.localizedDescription = \"BirdoVPN\"",
                    "mgr.onDemandRules = nil", "mgr.isOnDemandEnabled = false"]
        assertInOrder(["TunnelBreakerStore.shared.setOnDemandArmed(false)", "do {", "try await ProfileSave.run(", "change: {"]
                      + sets + ["try await Self.save(mgr)", "reload: { try await self.reload(mgr) },",
                                "helps: ProfileSave.canHelp,", "isWanted: { await standing() == .wanted })",
                                "mgr.loadFromPreferences {", "try mgr.connection.startVPNTunnel()", "} catch {",
                                "deleteSharedSecret(account: \"wg_private_key\")"], in: connect)
        let before = try XCTUnwrap(connect.components(separatedBy: "try await ProfileSave.run(").first)
        for set in sets {
            XCTAssertFalse(before.contains(set), "\(set) is not set again on the system's copy")
        }
    }

    /// A new server for the session keeps the kill switch's rule as the app has
    /// it, and tells the tunnel only after the save. Then the rule is read.
    func testANewServerIsSavedThisWay() throws {
        let manager = try managerCode()
        assertInOrder(["throw VPNManagerError.noLiveSession", "writeSharedSecret(account: \"wg_private_key\", value: privateKey)",
                       "defer { refreshKillSwitchState() }", "let edit = profileEdits.begin()",
                       "try await ProfileSave.run(", "change: {", "mgr.protocolConfiguration = proto",
                       "store.setOnDemandMark(before)", "try await Self.save(mgr)",
                       "reload: { try await self.reload(mgr, keepingRuleFor: edit) },",
                       "isWanted: { self.profileEdits.isLatest(edit) })", "session.sendProviderMessage(data)"],
                      in: try body("private func applyLiveProfile(", in: manager))
        assertInOrder(["let dialsAgain = mgr.isOnDemandEnabled", "mgr.loadFromPreferences {", "await MainActor.run {",
                       "guard dialsAgain, let edit, self.profileEdits.isLatest(edit) else {", "self.keepRuleOff()", "return",
                       "self.manager?.onDemandRules = [connectRule]", "self.manager?.isOnDemandEnabled = true"],
                      in: try body("private func reload(", in: manager))
    }
}
