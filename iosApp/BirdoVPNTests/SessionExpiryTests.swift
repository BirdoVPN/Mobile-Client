import XCTest

/// A sign-in that is over takes neither the running VPN nor the account number with it, and
/// the app says what is true of that VPN. `SessionExpiry.swift` holds the rules and is run
/// here; the view models and VPNManager cannot be compiled into this bundle, so their source
/// is read.
final class SessionExpiryTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "SessionExpiryTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    /// A token as the server writes it, without a signature. `days` from `now`.
    private func token(_ account: String = "account-a", days: Double?) -> String {
        var claims: [String: Any] = ["sub": account]
        if let days { claims["exp"] = now.addingTimeInterval(days * 86_400).timeIntervalSince1970 }
        let body = (try? JSONSerialization.data(withJSONObject: claims)) ?? Data()
        let text = body.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "e30.\(text).x"
    }

    private func stored(_ token: String) -> KeychainLookup { .found(Data(token.utf8)) }

    // MARK: - The rules

    func testWhatAStartFindsOfTheLastSignIn() {
        let over = stored(token(days: -1)), good = stored(token(days: 1)), noDay = stored(token(days: nil))
        let locked = KeychainLookup.failed(-25308)
        let table: [(access: KeychainLookup, refresh: KeychainLookup, spent: Bool, StoredSignIn)] = [
            (.notFound, .notFound, false, .nothing),
            (good, good, false, .live),
            (over, good, false, .live),
            (good, over, false, .live),
            (over, over, false, .ranOut),
            (.notFound, over, false, .ranOut),
            (over, stored(token(days: 0)), false, .ranOut),
            // Over, and no day says why: the number does not stay.
            (over, noDay, false, .ended),
            (over, stored("not a token"), false, .ended),
            (over, .notFound, false, .ended),
            (over, over, true, .ended),
            (good, good, true, .ended),
            // One of them cannot be read: nothing is known.
            (locked, over, false, .unreadable),
            (over, locked, false, .unreadable),
            (.notFound, locked, false, .unreadable),
            (locked, locked, true, .unreadable),
        ]
        for (row, found) in table.enumerated() {
            XCTAssertEqual(StoredSignIn.of(access: found.access, refresh: found.refresh, refreshIsSpent: found.spent, now: now),
                           found.3, "row \(row)")
        }
    }

    func testATokenNamesItsAccountAndItsDay() {
        for account in ["account-a", "b", "cc", "~~~~~?????"] {
            let text = token(account, days: 2)
            XCTAssertEqual(TokenClaims.account(of: text), account)
            XCTAssertEqual(TokenClaims.expiry(of: text), now.addingTimeInterval(2 * 86_400))
        }
        let both = token("~~~~~?????", days: 2)
        XCTAssertTrue(both.contains("-") && both.contains("_"), "no token here is written with either")
        for broken in ["", "x", "a.b", "e30.e30.x", "e30.%%%.x"] {
            XCTAssertNil(TokenClaims.account(of: broken))
            XCTAssertNil(TokenClaims.expiry(of: broken))
        }
    }

    func testTheVPNStaysOnlyForItsOwnAccount() {
        XCTAssertFalse(LeftVPN.isKept(in: defaults))
        XCTAssertFalse(LeftVPN.staysOn(for: token(days: 1), in: defaults), "nothing is known of its owner")

        // Either of the two old tokens names the owner.
        let old = token(days: -1)
        let pairs: [[String?]] = [[old, nil], [nil, old], ["not a token", old]]
        for pair in pairs {
            LeftVPN.keep(ownerOf: pair, in: defaults)
            XCTAssertTrue(LeftVPN.isKept(in: defaults))
            let written = defaults.string(forKey: LeftVPN.ownerKey) ?? ""
            XCTAssertFalse(written.isEmpty || written.contains("account-a"), "the account is written down in clear")
            XCTAssertTrue(LeftVPN.staysOn(for: token(days: 1), in: defaults))
            XCTAssertFalse(LeftVPN.isKept(in: defaults), "it is asked once")
            XCTAssertFalse(LeftVPN.staysOn(for: token(days: 1), in: defaults))
        }

        LeftVPN.keep(ownerOf: [old], in: defaults)
        XCTAssertFalse(LeftVPN.staysOn(for: token("account-b", days: 1), in: defaults), "another account keeps it")
        LeftVPN.keep(ownerOf: [nil, nil], in: defaults)
        XCTAssertTrue(LeftVPN.isKept(in: defaults), "a VPN whose owner is not known may still be on")
        XCTAssertFalse(LeftVPN.staysOn(for: token(days: 1), in: defaults))
        LeftVPN.keep(ownerOf: [nil, nil], in: defaults)
        XCTAssertFalse(LeftVPN.staysOn(for: "not a token", in: defaults), "two unknown accounts are not the same")
    }

    func testTheWordsSayWhatIsTrueOfTheVPN() {
        for isProtected in [true, false] {
            XCTAssertEqual(LeftVPN.words(.off, isProtected: isProtected),
                           "Your session has expired and the VPN is off. Your traffic isn't protected. Sign in again.")
            XCTAssertNil(LeftVPN.words(.silent, isProtected: isProtected))
            XCTAssertNil(LeftVPN.words(nil, isProtected: isProtected))
        }
        XCTAssertEqual(LeftVPN.words(.answers, isProtected: true),
                       "Your session has expired. The VPN ends soon. Sign in again to keep it.")
        XCTAssertNil(LeftVPN.words(.answers, isProtected: false), "it says that a silent VPN is on")
        XCTAssertEqual(LeftVPN.wasAnotherAccounts,
                       "Your VPN belonged to the account that was signed in before. It is off now, and your traffic isn't protected. Tap Connect.")
    }

    func testAKeyIsGoneOnlyWhenTheKeychainSaysSo() {
        let key = KeychainLookup.found(Data([1])), locked = KeychainLookup.failed(-25308)
        XCTAssertEqual(LostVPNKey.hasKeys([key]), true)
        XCTAssertEqual(LostVPNKey.hasKeys([key, key]), true)
        XCTAssertEqual(LostVPNKey.hasKeys([.notFound]), false)
        XCTAssertEqual(LostVPNKey.hasKeys([key, .notFound]), false)
        XCTAssertEqual(LostVPNKey.hasKeys([.found(Data())]), false)
        XCTAssertEqual(LostVPNKey.hasKeys([locked, .notFound]), false)
        XCTAssertNil(LostVPNKey.hasKeys([locked]))
        XCTAssertNil(LostVPNKey.hasKeys([key, locked]))
    }

    /// Nobody is signed in, the rule is on, no VPN runs, and the keys are gone. Nothing else is
    /// asked.
    private let left = LostVPNKey.Look(isBusy: false, redials: true, hasKeys: LostVPNKey.hasKeys([.notFound, .notFound]))

    /// What the app finds at each look.
    @MainActor
    private final class Phone {
        private let looks: [LostVPNKey.Look]
        private(set) var asked = 0
        private(set) var pauses = 0

        init(_ looks: [LostVPNKey.Look]) { self.looks = looks }

        func isLost() async -> Bool {
            await LostVPNKey.isLost(look: {
                self.asked += 1
                return self.looks[min(self.asked, self.looks.count) - 1]
            }, pause: { self.pauses += 1 })
        }
    }

    @MainActor
    func testTheVPNEndsOnlyAfterTwoLooksThatAgree() async {
        let lost = Phone([left, left])
        let isLost = await lost.isLost()
        XCTAssertTrue(isLost)
        XCTAssertEqual([lost.asked, lost.pauses], [2, 1])

        var others = [left, left, left, left]
        others[0].hasKeys = nil
        others[1].hasKeys = true
        others[2].isBusy = true
        others[3].redials = false
        for other in others {
            for looks in [[left, other], [other]] {
                let phone = Phone(looks)
                let ends = await phone.isLost()
                XCTAssertFalse(ends, "\(other)")
                XCTAssertEqual([phone.asked, phone.pauses], [looks.count, looks.count - 1], "\(other)")
            }
        }
        XCTAssertGreaterThanOrEqual(LostVPNKey.pause, .seconds(1))
        XCTAssertEqual(LostVPNKey.ended,
                       "The VPN could not start again. It is off now, and your traffic isn't protected. Tap Connect.")
    }

    // MARK: - The app uses them (its models and views cannot be compiled into this bundle)

    /// The code without its comments (SwiftSourceScan).
    private func code(_ relative: String) throws -> String {
        // .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// From `start` to the end of that member, on one line, failing when absent.
    private func member(_ start: String, in text: String, line: UInt = #line) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "not found: \(start)", line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }\n", range: from.upperBound..<text.endIndex),
                               "no end after: \(start)", line: line)
        return text[from.lowerBound..<to.upperBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func assertInOrder(_ steps: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for step in steps {
            guard let found = text.range(of: step, range: from..<text.endIndex) else {
                return XCTFail("missing or out of order: \(step)", line: line)
            }
            from = found.upperBound
        }
    }

    private func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// The start that finds the sign-in over: the VPN keeps its keys, the owner is written down
    /// before the tokens go, and the number stays when the day was over.
    func testAStartKeepsWhatTheVPNNeedsAndTheNumber() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let start = try member("init(api: APIClient = .shared", in: auth)
        assertInOrder(["if sessionLive {", "} else if install.storedSessionUnusable { LocalSignOut.wipe(keychain) keychain.clearKeptNumber() } else { endStoredSignIn() }"],
                      in: start)
        XCTAssertEqual(count("LocalSignOut", in: start), 1)
        XCTAssertFalse(start.contains("nonymous"), "a start of the app changes the stored number")
        let end = try member("private func endStoredSignIn() {", in: auth)
        assertInOrder(["StoredSignIn.of(access: access, refresh: refresh, refreshIsSpent: keychain.storedRefreshTokenIsSpent, now: Date())",
                       "case .live, .unreadable: return",
                       "case .ranOut: break",
                       "case .ended: keychain.clearAnonymousId() }",
                       "LeftVPN.keep(ownerOf: [refresh, access]",
                       "keychain.clearSignIn() }"], in: end)
        for item in ["access", "refresh"] {
            XCTAssertTrue(end.contains("let \(item) = keychain.hostLookup(.\(item)Token)"), item)
        }
        let keychain = try code("iosApp/Services/KeychainService.swift")
        let clear = try member("func clearSignIn() {", in: keychain)
        assertInOrder(["session.clear(in: self)", "delete(.userEmail)", "delete(.signInMethod)", "delete(.heldDeletionFiledHere)"],
                      in: clear)
        XCTAssertFalse(clear.contains("hared"), "the VPN that runs on loses its keys")
        XCTAssertFalse(clear.contains("nonymousId"), "the number goes with every session")
    }

    /// The keys, and the token the VPN checks in with, stay as long as the VPN may be on, and
    /// no longer.
    func testTheKeysGoWhenTheVPNIsOff() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let off = try member("private func leftVPNIsOff(wasOn: Bool) {", in: vm)
        assertInOrder(["guard LeftVPN.isKept(in: .standard) else { return }", "LeftVPN.forget(in: .standard)",
                       "keychain.clearAllSharedSecrets()", "leftVPN = wasOn ? .off : nil"], in: off)
        let reset = try member("private func resetSessionState() {", in: vm)
        XCTAssertTrue(reset.contains("leftVPNIsOff(wasOn: true)"))
        let status = try member("private func handleStatusChange(_ status: NEVPNStatus) {", in: vm)
        assertInOrder(["let wasConnected = isConnected", "case .disconnected, .invalid:",
                       "if !redialsOnDrop { leftVPNIsOff(wasOn: wasConnected) }", "case .disconnecting:"], in: status)
        XCTAssertEqual(count("leftVPNIsOff(", in: vm), 3)
        // A tap on Disconnect says nothing about it.
        let disconnect = try member("func disconnect() {", in: vm)
        assertInOrder(["forgetLeftVPN()", "vpnManager.disconnect()", "resetSessionState()"], in: disconnect)
    }

    /// The sentence that calls the VPN on needs an answer of the tunnel, asked for at every
    /// check, and "Protected".
    func testOnlyATunnelThatAnswersIsCalledOn() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let ask = try member("private func askLeftVPN() {", in: vm)
        assertInOrder(["guard LeftVPN.isKept(in: .standard), vpnManager.tunnelIsUp == true, !isAskingLeftVPN else { return }",
                       "let answers = await self?.vpnManager.tunnelAnswers() ?? false",
                       "guard LeftVPN.isKept(in: .standard), self.vpnManager.tunnelIsUp == true else { return }",
                       "self.leftVPN = answers ? .answers : .silent"], in: ask)
        XCTAssertEqual(count(".answers", in: vm), 1, "another path calls it on")
        let words = try member("var leftVPNWords: String? {", in: vm)
        XCTAssertTrue(words.contains("LeftVPN.words(leftVPN, isProtected: isProtected && !isReconnecting)"))
        let check = try member("func checkCircuitBreaker() {", in: vm)
        assertInOrder(["actOnTunnelHeartbeat() checkLostKey() askLeftVPN()", "let store = TunnelBreakerStore.shared"], in: check)
    }

    /// Home shows the sentence before every other one, with the way back beside it.
    func testHomeSaysItWithTheWayBack() throws {
        let home = try code("iosApp/Views/HomeView.swift")
        let panel = try member("private var bottomPanel: some View {", in: home)
        assertInOrder(["if let words = vpnVM.leftVPNWords { ErrorBanner(words,",
                       "authVM.requestSignIn(.generic, saying: SignedOutNotice.expired)",
                       "} else if let trip = vpnVM.breakerTrip {",
                       "if isGuest, vpnVM.leftVPNWords == nil, authVM.keptNumber == nil { guestNote }"], in: panel)
    }

    /// Another account's VPN ends before the new session is used. The same account keeps it,
    /// and it is built again on its route, because it checks in with the sign-in that is over.
    func testASignInDecidesAboutTheVPNFirst() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let step = "sessionEpoch &+= 1 onSignedIn?(LeftVPN.staysOn(for: tokens.accessToken, in: .standard))"
        let complete = try member("private func completeAuthentication(", in: auth)
        assertInOrder(["keychain.save(accessToken:", step, "await api.beginSession()"], in: complete)
        let number = try member("func acknowledgeAnonymousId() {", in: auth)
        assertInOrder(["keychain.save(accessToken:", step, "isLoggedIn = true", ".beginSession()"], in: number)
        XCTAssertEqual(count("onSignedIn?(", in: auth), 2)
        let root = try code("iosApp/ContentView.swift")
        XCTAssertEqual(count("authVM.onSignedIn = { [weak vpnVM] keepsVPN in", in: root), 1)
        XCTAssertEqual(count("vpnVM?.signedIn(keepsVPN: keepsVPN)", in: root), 1)
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let signedIn = try member("func signedIn(keepsVPN: Bool) {", in: vm)
        assertInOrder(["forgetLeftVPN()",
                       "guard isConnected || isConnecting || isReconnecting || vpnManager.killSwitchState?.redialsOnDrop == true else { return }",
                       "guard !keepsVPN else { isQueuedForSignIn = !reapplyQueued reapplyQueued = true return }",
                       "tearDownForAccountDeletion()", "clearCircuitBreaker()",
                       "TunnelBreakerStore.shared.clearHeartbeatRecords()", "error = LeftVPN.wasAnotherAccounts"], in: signedIn)
        let list = try member("func loadServers(forceRefresh: Bool = false) {", in: vm)
        assertInOrder(["servers = list", "putRouteBack()", "applyQueuedReapply()"], in: list)
    }

    /// Nobody changed a setting: "Saved." is not said for a rebuild that waits for a sign-in, also
    /// when the VPN's route is not known. A setting that is changed meanwhile keeps its sentence.
    func testARebuildForASignInSpeaksOfNoSetting() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let queued = try member("private func applyQueuedReapply() {", in: vm)
        assertInOrder(["let saysNothing = isQueuedForSignIn && settingsNote == nil", "reapplyQueued = false", "reapplySettings()",
                       "guard saysNothing else { return }", "settingsNote = nil", "isQueuedForSignIn = reapplyQueued }"], in: queued)
        let change = try member("func reapplySettings() {", in: vm)
        assertInOrder(["case .queue:", "reapplyQueued = true isQueuedForSignIn = false return", "case .apply:", "reapplyQueued = false"],
                      in: change)
        let queue = try member("private var reapplyQueued = false {", in: vm)
        XCTAssertTrue(queue.contains("didSet { if !reapplyQueued { isQueuedForSignIn = false } }"))
        XCTAssertEqual(count("isQueuedForSignIn = ", in: vm), 5, "declared, the queue is empty, a setting, the rebuild, the sign-in")
    }

    /// Without a sign-in the app sends no check-in of its own and asks for no new key.
    func testNobodySignedInAsksTheServerForNothing() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let beat = try member("private func sendHeartbeat() async {", in: vm)
        assertInOrder(["guard hasSession, isConnected, let keyId = activeKeyId else { return }", "api.heartbeat("], in: beat)
        let act = try member("private func actOnTunnelHeartbeat() {", in: vm)
        assertInOrder(["guard let handOff = store.heartbeatHandOff else { return }",
                       "guard keychain.accessToken != nil || keychain.refreshToken != nil else { return }",
                       "switch HeartbeatHandOffGate.admit("], in: act)
    }

    /// The parts that end a VPN whose key is gone.
    private func lostKeyParts() throws -> [String] {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        return [try member("private func checkLostKey() {", in: vm),
                try member("private var keyLook: LostVPNKey.Look {", in: vm),
                try member("var hasTunnelKeys: Bool? {", in: try code("iosApp/Services/VPNManager.swift"))]
    }

    /// The rule goes off, and the app says so.
    func testAVPNWhoseKeyIsGoneEnds() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let every = try member("func checkCircuitBreaker() {", in: vm)
        assertInOrder(["checkLostKey()", "let store = TunnelBreakerStore.shared"], in: every)
        let check = try member("private func checkLostKey() {", in: vm)
        assertInOrder(["guard !isCheckingKey, keyLook.isLost else { return }", "await LostVPNKey.isLost(",
                       "Task.sleep(for: LostVPNKey.pause)", "self.isCheckingKey = false",
                       "guard isLost, self.vpnManager.failOpenAndStop() else { return }",
                       "self.releaseServerSlot()", "self.resetSessionState()", "self.clearCircuitBreaker()",
                       "self.error = LostVPNKey.ended"], in: check)
        let look = try member("private var keyLook: LostVPNKey.Look {", in: vm)
        assertInOrder(["vpnManager.tunnelIsUp == true",
                       "vpnManager.killSwitchState?.redialsOnDrop == true && killSwitchSystem?.redialsOnDrop == true",
                       "hasKeys: redials && !isBusy ? vpnManager.hasTunnelKeys : nil"], in: look)
        let manager = try code("iosApp/Services/VPNManager.swift")
        let keys = try member("var hasTunnelKeys: Bool? {", in: manager)
        assertInOrder(["\"wg-private-key-ref\"", "\"wg_private_key\"", "\"wg-preshared-key-ref\"", "LostVPNKey.hasKeys("], in: keys)
        // The stop that follows does not write another reason over the sentence.
        let status = try member("private func handleStatusChange(_ status: NEVPNStatus) {", in: vm)
        XCTAssertTrue(status.contains("if isConnected || isConnecting, error != LostVPNKey.ended {"))
    }

    /// The first start after an update: it goes by what the phone holds now, never by something
    /// that an earlier start of this version wrote down.
    func testTheFirstStartAfterAnUpdateFindsAKeyThatIsGone() throws {
        for part in try lostKeyParts() {
            for word in ["LeftVPN", "UserDefaults"] {
                XCTAssertFalse(part.contains(word), "it depends on \(word)")
            }
        }
    }

    /// Nobody has to be signed in for it.
    func testAKeyThatIsGoneIsFoundWithNobodySignedIn() throws {
        for part in try lostKeyParts() {
            for word in ["igned", "hasSession", "Token", "guest", "Guest"] {
                XCTAssertFalse(part.contains(word), "it depends on \(word)")
            }
        }
    }

    /// A stop that comes before the profile is loaded still ends the VPN. Without it the rule
    /// stays on, and the keys are gone.
    func testAStopBeforeTheProfileIsThereIsCarriedOut() throws {
        let manager = try code("iosApp/Services/VPNManager.swift")
        let stop = try member("func disconnect() {", in: manager)
        assertInOrder(["deleteSharedSecret(account: Self.heartbeatTokenAccount)",
                       "guard let mgr = manager else { stopLock.withLock { stopWaits = true } return }"], in: stop)
        let load = try member("private func loadManager() {", in: manager)
        assertInOrder(["self.manager = existing", "DispatchQueue.main.async {",
                       "guard !self.takeWaitingStop() else { return self.disconnect() }", "self.onStatusChange?(status)"], in: load)
        let connect = try member("func connect(config: ", in: manager)
        assertInOrder(["_ = takeWaitingStop() let mgr = try await ensureManager()", "standing() == .wanted"], in: connect)
        XCTAssertEqual(count("stopWaits = true", in: manager), 1)
    }
}
