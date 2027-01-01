import XCTest

/// A connect takes seconds, and the user can sign out in them. The answer of a dial that has
/// ended starts no tunnel, and the connection the server made for it is released.
final class LateDialTests: XCTestCase {

    // MARK: - The rule

    /// What the app keeps about its dials, and the tunnel. `signOut` and `disconnect` are
    /// one here: both move the counter and stop what runs at that moment.
    @MainActor
    private final class Phone {
        private var latest = 0
        private var endings = 0
        private(set) var tunnelRuns = false
        private(set) var stops = 0

        func beginDial() -> (dial: Int, generation: Int) {
            latest += 1
            return (latest, endings)
        }

        func standing(of dial: (dial: Int, generation: Int)) -> DialStanding {
            .of(dial: dial.dial, latest: latest, generation: dial.generation, current: endings)
        }

        func startTunnel() { tunnelRuns = true }

        func stopTunnel() {
            stops += 1
            tunnelRuns = false
        }

        func signOut() {
            endings += 1
            stopTunnel()
        }
    }

    private struct SetupFailed: Error {}

    @MainActor
    func testADialNobodyEndedGoesOn() async throws {
        let phone = Phone()
        let dial = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: dial) },
                                                begin: { phone.startTunnel() },
                                                stop: { phone.stopTunnel() })
        XCTAssertTrue(runs)
        XCTAssertTrue(phone.tunnelRuns)
        XCTAssertEqual(phone.stops, 0)
    }

    /// Signed out while the profile was being saved: the question before the start says no,
    /// and nobody is shown an error.
    @MainActor
    func testASignOutBeforeTheStartStartsNothing() async throws {
        let phone = Phone()
        let dial = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: dial) }, begin: {
            phone.signOut()
            // As VPNManager.connect.
            guard phone.standing(of: dial) == .wanted else { throw CancellationError() }
            phone.startTunnel()
        }, stop: { phone.stopTunnel() })
        XCTAssertFalse(runs)
        XCTAssertFalse(phone.tunnelRuns)
    }

    /// The sign-out falls between the last question and the start: its own stop finds no
    /// tunnel. Whoever comes second stops it.
    @MainActor
    func testASignOutBetweenTheLastQuestionAndTheStartLeavesNoTunnel() async throws {
        let phone = Phone()
        let dial = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: dial) }, begin: {
            guard phone.standing(of: dial) == .wanted else { throw CancellationError() }
            phone.signOut()
            phone.startTunnel()
        }, stop: { phone.stopTunnel() })
        XCTAssertFalse(runs)
        XCTAssertFalse(phone.tunnelRuns, "the tunnel still runs")
        XCTAssertEqual(phone.stops, 2)
    }

    /// Signed out, signed in again and connected, while the first dial was still out. The
    /// tunnel is the second dial's.
    @MainActor
    func testAnOldDialLeavesTheNextOnesTunnelAlone() async throws {
        let phone = Phone()
        let old = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: old) }, begin: {
            phone.signOut()
            XCTAssertEqual(phone.standing(of: old), .ended)
            let next = phone.beginDial()
            phone.startTunnel()
            XCTAssertEqual(phone.standing(of: next), .wanted)
            XCTAssertEqual(phone.standing(of: old), .replaced)
        }, stop: { phone.stopTunnel() })
        XCTAssertFalse(runs)
        XCTAssertTrue(phone.tunnelRuns, "the old dial stopped the new one's tunnel")
        XCTAssertEqual(phone.stops, 1)
    }

    /// A failure is the user's to read only while somebody waits for the dial.
    @MainActor
    func testAFailureCountsOnlyWhileTheDialIsWanted() async throws {
        for signsOut in [false, true] {
            let phone = Phone()
            let dial = phone.beginDial()
            do {
                let runs = try await DialStanding.start(standing: { phone.standing(of: dial) }, begin: {
                    if signsOut { phone.signOut() }
                    throw SetupFailed()
                }, stop: { phone.stopTunnel() })
                XCTAssertFalse(runs)
                XCTAssertTrue(signsOut, "a failed start is not reported")
            } catch is SetupFailed {
                XCTAssertFalse(signsOut, "the failure of an ended dial is reported")
            }
        }
    }

    // MARK: - The app uses it (its models and views cannot be compiled into this bundle)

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

    /// Connect: asked before the server's answer is used, before a failure is shown, and
    /// around the start.
    func testConnectAsksBeforeItUsesTheAnswer() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let connect = try member("func connect(userInitiated: Bool = true) {", in: vm)
        assertInOrder(["relayRetryGeneration &+= 1",
                       "let dial = beginDial() let bearer = api.storedAccessToken Task { do { let config = try await api.getConnectConfig(",
                       "guard standing(of: dial) == .wanted else { releaseUnused(config.keyId, of: dial, dialledWith: bearer) return }",
                       "setActiveKeyId(config.keyId)",
                       "do { guard try await startTunnel(config, for: dial) else { return } } catch { releaseServerSlot()",
                       "} catch { guard standing(of: dial) == .wanted else { return } holdAutomaticDials("], in: connect)
        XCTAssertEqual(count("setActiveKeyId(", in: connect), 1)
    }

    /// Multi-Hop the same, and once more after the teardown it may begin with. The pair has
    /// ONE key at the server, the entry's, and its release takes the exit down too.
    func testAMultiHopConnectAsksTheSame() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pair = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["let dial = beginDial() let bearer = api.storedAccessToken if isConnected {",
                       "await awaitTeardown() isTearingDownForRedial = false guard standing(of: dial) == .wanted else { return false } }",
                       "let config = try await api.getMultiHopConfig(",
                       "guard standing(of: dial) == .wanted else { releaseUnused(config.keyId, of: dial, dialledWith: bearer) return false }",
                       "setActiveKeyId(config.keyId)",
                       "guard try await startTunnel(config, for: dial) else { return false } activeMultiHop =",
                       "} catch { releaseServerSlot()",
                       "} catch { guard standing(of: dial) == .wanted else { return false } holdAutomaticDials("], in: pair)
        XCTAssertEqual(count("setActiveKeyId(", in: pair), 1)
    }

    /// Nothing else starts a tunnel, and everything that ends a dial moves the counter and
    /// takes "Connecting…" back, because the dial itself does not.
    func testOneWayToStartAndEveryEndingCounts() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertEqual(count("vpnManager.connect(", in: vm), 1)
        let start = try member("private func startTunnel(", in: vm)
        assertInOrder(["try await DialStanding.start( standing: { standing(of: dial) },",
                       "try await vpnManager.connect(config: config) { [weak self] in self?.standing(of: dial) ?? .ended }",
                       "stop: { vpnManager.disconnect() })"], in: start)
        let begin = try member("private func beginDial() -> Dial {", in: vm)
        assertInOrder(["dialsBegun &+= 1",
                       "Dial(number: dialsBegun, generation: relayRetryGeneration, account: accountGeneration)"], in: begin)
        XCTAssertEqual(count("dialsBegun &+= 1", in: vm), 1)
        let standing = try member("private func standing(of dial: Dial) -> DialStanding {", in: vm)
        XCTAssertTrue(standing.contains(
            ".of(dial: dial.number, latest: dialsBegun, generation: dial.generation, current: relayRetryGeneration)"))
        for ending in ["func disconnect() {", "func disconnectForSignOut() async -> SignOutRelease? {", "func tearDownForAccountDeletion() -> Bool {"] {
            let body = try member(ending, in: vm)
            assertInOrder(["relayRetryGeneration &+= 1", "vpnManager.disconnect()", "resetSessionState()"], in: body)
        }
        let reset = try member("private func resetSessionState() {", in: vm)
        XCTAssertTrue(reset.contains(" isConnecting = false "))
    }

    /// The release of a key that was never used: one DELETE without a refresh, and after a
    /// sign-out with the token of the account that dialled.
    func testAnUnusedKeyIsReleasedForItsOwnAccount() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let release = try member("private func releaseUnused(", in: vm)
        assertInOrder(["let bearer = dial.account == accountGeneration ? api.storedAccessToken : bearerThen",
                       "await api.releasePeerForSignOut(keyId: keyId, bearer: bearer)"], in: release)
        XCTAssertEqual(count("api.", in: release), 2)
        // Every sign-out counts, before anything else of it, and nothing else does.
        let signOut = try member("func resetForLogout() {", in: vm)
        assertInOrder(["accountGeneration &+= 1", "disconnect()"], in: signOut)
        XCTAssertEqual(count("accountGeneration &+= 1", in: vm), 1)
        XCTAssertEqual(count("private var accountGeneration: UInt64 = 0", in: vm), 1)
    }

    /// The manager asks after each wait: before the first key is written and directly before
    /// the only start. What a dial wrote that has ended goes; the next dial's stays.
    func testTheManagerAsksBeforeItWritesAndBeforeItStarts() throws {
        let manager = try code("iosApp/Services/VPNManager.swift")
        let connect = try member("func connect(config: VPNConnectionConfig,", in: manager)
        assertInOrder(["let mgr = try await ensureManager() guard await standing() == .wanted else { throw CancellationError() }",
                       "writeSharedSecret(account: \"wg_private_key\"",
                       "mgr.loadFromPreferences",
                       "guard await standing() == .wanted else { throw CancellationError() } try mgr.connection.startVPNTunnel()",
                       "} catch { let now = await standing() if now == .replaced { throw error }",
                       "deleteSharedSecret(account: \"wg_private_key\")",
                       "if now == .ended { scrubHeartbeatCredentials() }"], in: connect)
        XCTAssertEqual(count("startVPNTunnel(", in: manager), 1)
    }
}
