import XCTest

/// The second try to save a change of the VPN profile, run against a stand-in
/// for iOS that refuses a save when its copy was changed since the app loaded it.
final class ProfileSaveTests: XCTestCase {

    private struct Copy: Equatable {
        /// Counts the changes of the system's copy.
        var number = 1
        var dialsAgain = false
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
        for (change, begin, edit) in [
            ("func connect(config:", "profileEdits.begin(rule: false)", "mgr.protocolConfiguration = proto"),
            ("private func applyLiveProfile(", "profileEdits.begin()", "proto.providerConfiguration = persisted"),
            ("func disconnect() {", "profileEdits.begin(rule: false)", "mgr.isOnDemandEnabled = false"),
            ("func failOpenAndStop() -> Bool {", "profileEdits.begin(rule: false)", "Self.applyKillSwitchFlags("),
        ] {
            assertInOrder([begin, edit, "saveToPreferences {"], in: try body(change, in: manager))
        }
    }
}
