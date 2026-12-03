import XCTest

/// BirdoShield (D18) FLEET GATE — pins `BirdoShieldGate`, the rule behind the
/// BirdoShield row in `VpnSettingsView`.
///
/// `DNS_FILTERING_ENABLED` is a fleet-wide rollout switch. While it is off,
/// birdo-web's `WireguardService.resolveDnsServers` IGNORES the per-device
/// `dnsFiltering` connect flag and hands the tunnel the normal resolver — so a
/// row the user can switch ON claims something the server will not do. That is
/// the estate's "never render reassurance from missing data" rule, and it is
/// what birdo-web#465's `dnsFilteringAvailable` exists to let clients avoid.
///
/// Same cases as Android's `BirdoShieldAvailabilityTest` and the desktop
/// `BirdoShieldToggle.test.tsx`, so the three clients agree on what
/// "unavailable" means — most importantly on what UNKNOWN means.
final class BirdoShieldGateTests: XCTestCase {

    // MARK: - The row

    func testGateOffHidesTheRowAndReadsOff() {
        // Preference is ON — the user turned BirdoShield on while the gate was
        // up. It must still read OFF now.
        let row = BirdoShieldGate.row(preference: true, available: false)

        XCTAssertFalse(row.isOn, "the row must not read ON while the server ignores the flag")
        XCTAssertFalse(row.isEnabled, "the row must not be switchable")
        XCTAssertFalse(row.isVisible, "the row is hidden while the fleet gate is off (owner 2026-11-13)")
    }

    /// The gate never clears the user's choice: `row` is pure and cannot write,
    /// so the same preference comes straight back when the gate does.
    func testGateOffDoesNotClearThePreference() {
        let stored = true
        _ = BirdoShieldGate.row(preference: stored, available: false)

        let restored = BirdoShieldGate.row(preference: stored, available: true)
        XCTAssertTrue(restored.isOn, "the user's own choice returns with the gate")
        XCTAssertTrue(restored.isEnabled)
        XCTAssertTrue(restored.isVisible, "the row comes back with the gate")
    }

    func testGateOnFollowsThePreference() {
        XCTAssertEqual(
            BirdoShieldGate.row(preference: true, available: true),
            BirdoShieldGate.Row(isOn: true, isEnabled: true, isVisible: true)
        )
        XCTAssertEqual(
            BirdoShieldGate.row(preference: false, available: true),
            BirdoShieldGate.Row(isOn: false, isEnabled: true, isVisible: true)
        )
    }

    /// `nil` is a cold start before the fetch lands, a failed fetch, or a web
    /// deploy older than #465. Owner 2026-11-13: unknown HIDES the row and it
    /// reads off, like an explicit off; it appears when the fetch confirms the
    /// gate.
    func testUnknownGateHidesTheRowAndReadsOff() {
        let row = BirdoShieldGate.row(preference: true, available: nil)
        XCTAssertFalse(row.isOn, "unknown must not read as on")
        XCTAssertFalse(row.isEnabled)
        XCTAssertFalse(row.isVisible, "the row is not shown until the gate is known to be on")
    }

    // MARK: - The wire shape

    /// `false` and "key absent" must stay distinguishable, and the fields this
    /// client does not model must be ignored rather than rejected: a decode
    /// failure is treated exactly like a network error, which would silently
    /// turn every future web-side addition into "gate unknown".
    func testDecodingDistinguishesFalseFromAbsent() throws {
        func decode(_ json: String) throws -> ClientConfigResponse {
            try JSONDecoder().decode(ClientConfigResponse.self, from: Data(json.utf8))
        }

        XCTAssertEqual(try decode(#"{"dnsFilteringAvailable":true}"#).dnsFilteringAvailable, true)
        XCTAssertEqual(try decode(#"{"dnsFilteringAvailable":false}"#).dnsFilteringAvailable, false)
        XCTAssertNil(
            try decode(#"{"version":1}"#).dnsFilteringAvailable,
            "a pre-#465 payload omits the key entirely — that is unknown, not off"
        )
    }

    func testTheUnmodelledHalfOfTheRealPayloadIsIgnored() throws {
        let payload = """
        {
          "version": 1,
          "certPins": { "hosts": { "birdo.app": { "pins": [] } } },
          "dnsFilteringAvailable": false,
          "features": { "RECON": { "dnsFiltering": true, "stealthMode": false } },
          "consent": { "vpnDisclaimer": "...", "dataCollection": "..." },
          "minimumVersions": { "android": "1.0.0", "windows": "1.0.0" }
        }
        """
        let cfg = try JSONDecoder().decode(ClientConfigResponse.self, from: Data(payload.utf8))
        XCTAssertEqual(cfg.dnsFilteringAvailable, false)
        XCTAssertFalse(
            BirdoShieldGate.row(preference: true, available: cfg.dnsFilteringAvailable).isEnabled,
            "the decoded gate must drive the row"
        )
    }

    // MARK: - MR-2373: a gate flipped while connected (owner 2026-11-20)
    //
    // When the server turns the gate on during a CONNECTED session the app does
    // not reconnect; the row says "Applies when you next connect". Same cases
    // as Android's BirdoShieldAvailabilityTest (MR-2373).

    func testARowReadingOnOverASessionDialledWithTheGateOffSaysItAppliesWhenYouNextConnect() {
        let row = BirdoShieldGate.row(preference: true, available: true, sessionGate: false)
        XCTAssertTrue(row.isVisible)
        XCTAssertTrue(row.isOn, "the switch still shows the user's choice")
        XCTAssertTrue(row.isEnabled, "and can still be switched (a user's flip re-dials, as before)")
        XCTAssertTrue(row.appliesWhenNextConnected)
    }

    func testNoNoteWhenThereIsNothingForTheNextConnectToApply() {
        // Dialled under the gate on: the session already filters.
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: true, sessionGate: true).appliesWhenNextConnected)
        // No connected session.
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: true, sessionGate: nil).appliesWhenNextConnected)
        // The preference is off: the gate changes nothing for this session.
        XCTAssertFalse(BirdoShieldGate.row(preference: false, available: true, sessionGate: false).appliesWhenNextConnected)
        // Gate off and the session dialled with it off, or no session: hidden (11-13).
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: false, sessionGate: false).isVisible)
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: false, sessionGate: nil).isVisible)
        // Gate UNKNOWN (no fetch has answered) is not a flip: hidden, no note.
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: nil, sessionGate: true).isVisible)
        // With no session the row is what it always was.
        XCTAssertEqual(
            BirdoShieldGate.row(preference: true, available: true),
            BirdoShieldGate.Row(isOn: true, isEnabled: true, isVisible: true)
        )
    }

    /// Owner 2026-11-25: the gate turned OFF while connected. The session was
    /// dialled under it and still filters, so the row stays, with the note,
    /// until that session ends. Owner L1 (2026-12-02): the switch reads OFF,
    /// greyed, so it always shows what the NEXT connect gets and the note says
    /// when; the running session is not reconfigured.
    func testAGateTurnedOffWhileConnectedShowsTheRowOffAndGreyedWithTheNoteUntilTheSessionEnds() {
        let row = BirdoShieldGate.row(preference: true, available: false, sessionGate: true)
        XCTAssertTrue(row.isVisible, "shown while that session still filters")
        XCTAssertFalse(row.isOn, "reads OFF: what the next connect gets (owner L1, 2026-12-02)")
        XCTAssertFalse(row.isEnabled, "greyed: the fleet does not offer it now")
        XCTAssertTrue(row.appliesWhenNextConnected)
        XCTAssertEqual(
            row,
            BirdoShieldGate.Row(isOn: false, isEnabled: false, isVisible: true, appliesWhenNextConnected: true)
        )
        // The session never filtered (preference off): hidden.
        XCTAssertFalse(BirdoShieldGate.row(preference: false, available: false, sessionGate: true).isVisible)
        // After the next connect (dialled with the gate off), or disconnected (no session gate): hidden.
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: false, sessionGate: false).isVisible)
        XCTAssertFalse(BirdoShieldGate.row(preference: true, available: false, sessionGate: nil).isVisible)
    }

    func testTheNoteIsTheOwnersWords() {
        XCTAssertEqual(BirdoShieldGate.nextConnectNotice, "Applies when you next connect")
    }

    /// The gate a dial was built under is the client's own record, injected by
    /// APIClient: a server can never set it.
    func testTheDialledGateIsNeverReadFromTheWire() throws {
        let json = #"{"endpoint":"1.2.3.4:51820","serverPublicKey":"pk","assignedIp":"10.0.0.2","dialedShieldGate":true}"#
        let config = try JSONDecoder().decode(VPNConnectionConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.dialedShieldGate)
    }

    // MARK: - Review of #674 (2026-12-02): M1, L2, L3

    /// A UserDefaults domain of this test's own, removed afterwards.
    private func scratchDefaults() throws -> UserDefaults {
        let name = "BirdoShieldGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return defaults
    }

    /// Review M1: the tunnel extension outlives the app, so a relaunch under a
    /// live session must get back the gate THAT session was dialled under.
    /// The record is bound to the session's own server key (`last_key_id`),
    /// so another session, or another account's, never reads it.
    func testTheSessionsGateIsRestoredForTheSameSessionKeyOnly() throws {
        let d = try scratchDefaults()
        BirdoShieldGate.SessionGateRecord.save(gate: true, keyId: "key-A", defaults: d)
        XCTAssertEqual(BirdoShieldGate.SessionGateRecord.restore(keyId: "key-A", defaults: d), true)
        XCTAssertNil(BirdoShieldGate.SessionGateRecord.restore(keyId: "key-B", defaults: d),
                     "another session never reads this one's gate")
        XCTAssertNil(BirdoShieldGate.SessionGateRecord.restore(keyId: nil, defaults: d),
                     "no session handle restored, no gate")
        // A gate OFF comes back as OFF, not as unknown; a new session's record replaces the old one.
        BirdoShieldGate.SessionGateRecord.save(gate: false, keyId: "key-B", defaults: d)
        XCTAssertEqual(BirdoShieldGate.SessionGateRecord.restore(keyId: "key-B", defaults: d), false)
        XCTAssertNil(BirdoShieldGate.SessionGateRecord.restore(keyId: "key-A", defaults: d))
    }

    /// Review M1: the record goes when the session does, and only a gate bound
    /// to a session key is ever stored.
    func testTheSessionsGateIsForgottenWhenTheSessionEnds() throws {
        let d = try scratchDefaults()
        let key = BirdoShieldGate.SessionGateRecord.defaultsKey
        BirdoShieldGate.SessionGateRecord.save(gate: true, keyId: "key-A", defaults: d)
        XCTAssertNotNil(d.object(forKey: key), "kept while the session lives")
        // resetSessionState: the session is over.
        BirdoShieldGate.SessionGateRecord.save(gate: nil, keyId: nil, defaults: d)
        XCTAssertNil(d.object(forKey: key))
        // setActiveKeyId(nil): no session handle, so the record describes nothing.
        BirdoShieldGate.SessionGateRecord.save(gate: true, keyId: "key-A", defaults: d)
        BirdoShieldGate.SessionGateRecord.clear(defaults: d)
        XCTAssertNil(d.object(forKey: key))
        // A gate with no key could not be bound to a session: never stored.
        BirdoShieldGate.SessionGateRecord.save(gate: true, keyId: nil, defaults: d)
        XCTAssertNil(d.object(forKey: key))
        BirdoShieldGate.SessionGateRecord.save(gate: true, keyId: "", defaults: d)
        XCTAssertNil(d.object(forKey: key))
        // A damaged record reads as unknown, never as a gate.
        d.set(Data("not a record".utf8), forKey: key)
        XCTAssertNil(BirdoShieldGate.SessionGateRecord.restore(keyId: "key-A", defaults: d))
    }

    /// Review missing test 1 (M1): iOS kills the app under a live tunnel, and
    /// the user opens it again. The VM restores the record for its restored
    /// key (source pin below), and the row keeps the note in both directions.
    func testARelaunchUnderALiveTunnelKeepsTheNoteInBothDirections() throws {
        let d = try scratchDefaults()
        // OFF: dialled under the gate ON, then the server turned it OFF.
        BirdoShieldGate.SessionGateRecord.save(gate: true, keyId: "key-A", defaults: d)
        let off = BirdoShieldGate.row(
            preference: true, available: false,
            sessionGate: BirdoShieldGate.SessionGateRecord.restore(keyId: "key-A", defaults: d)
        )
        XCTAssertEqual(off, BirdoShieldGate.Row(isOn: false, isEnabled: false, isVisible: true, appliesWhenNextConnected: true),
                       "OFF, greyed, with the note, until that session ends")
        // ON: dialled under the gate OFF, then the server turned it ON.
        BirdoShieldGate.SessionGateRecord.save(gate: false, keyId: "key-A", defaults: d)
        let on = BirdoShieldGate.row(
            preference: true, available: true,
            sessionGate: BirdoShieldGate.SessionGateRecord.restore(keyId: "key-A", defaults: d)
        )
        XCTAssertTrue(on.isOn)
        XCTAssertTrue(on.appliesWhenNextConnected, "the PR's own 'Before' bug must not come back after a relaunch")
    }

    /// Review L3 (Android's A1-024 term): with Custom DNS on, `TunnelDns.resolve`
    /// replaces the server's resolver, so a session dialled under the gate
    /// never filtered and the next connect will not either. No note in either
    /// direction, and in the OFF direction the row stays hidden (2026-11-13).
    func testCustomDnsMeansThereIsNothingForTheNoteToPromise() {
        let off = BirdoShieldGate.row(preference: true, available: false, customDns: true, sessionGate: true)
        XCTAssertFalse(off.isVisible)
        XCTAssertFalse(off.appliesWhenNextConnected)
        let on = BirdoShieldGate.row(preference: true, available: true, customDns: true, sessionGate: false)
        XCTAssertFalse(on.appliesWhenNextConnected)
        // Custom DNS off: both notes as before.
        XCTAssertTrue(BirdoShieldGate.row(preference: true, available: false, customDns: false, sessionGate: true)
            .appliesWhenNextConnected)
        XCTAssertTrue(BirdoShieldGate.row(preference: true, available: true, customDns: false, sessionGate: false)
            .appliesWhenNextConnected)
    }

    /// Review L2 and missing test 5: a live rebuild that ends with the NEW peer
    /// as the session (a commit; the OS re-dialling the persisted new profile;
    /// failing closed on the new key) carries the gate the NEW request was
    /// built under. The VM derives it from this table (source pin below).
    func testEveryRebuildEndingThatLeavesTheNewPeerAsTheSessionCarriesItsGate() {
        XCTAssertTrue(LiveRebuildFollowUp.commitNew.sessionIsNewPeer)
        XCTAssertTrue(LiveRebuildFollowUp.handOffToOnDemandRedial.sessionIsNewPeer,
                      "the OS re-dials the persisted NEW profile")
        XCTAssertTrue(LiveRebuildFollowUp.stayFailedClosed(persistedProfileIsOld: false).sessionIsNewPeer,
                      "the new key is adopted")
        XCTAssertFalse(LiveRebuildFollowUp.stayFailedClosed(persistedProfileIsOld: true).sessionIsNewPeer)
        XCTAssertFalse(LiveRebuildFollowUp.revertToOld.sessionIsNewPeer)
        XCTAssertFalse(LiveRebuildFollowUp.releaseNewKey.sessionIsNewPeer)
        XCTAssertFalse(LiveRebuildFollowUp.nothing.sessionIsNewPeer)
    }

    /// Wiring the bundle cannot compile (the view and the view models pull in
    /// the whole app): the dial records its gate, the session carries it to
    /// the row, the row shows the note, and a fetched gate never re-dials.
    /// Review missing test 7: set on connect, kept on `.disconnected`, cleared
    /// on reset, restored at launch for the restored key (M1), and L2's
    /// rebuild endings derived from the tested table.
    func testTheConnectedSessionsGateReachesTheRowAndAFlipNeverReDials() throws {
        func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }
        func body(_ text: String, from start: String, to end: String) throws -> String {
            try XCTUnwrap(text.components(separatedBy: start).dropFirst().first?.components(separatedBy: end).first,
                          "\(start) not found")
        }
        let api = try source("iosApp/Services/APIClient.swift")
        XCTAssertEqual(count("let dnsFilteringEnabled = Self.dnsFilteringEnabled(gateOn: shieldGateOn)", in: api), 2,
                       "both connect bodies are built under the gate they record")
        XCTAssertEqual(count("config.dialedShieldGate = shieldGateOn", in: api), 2)
        // Review missing test 2: one read of the gate per connect, shared by the body and the session.
        XCTAssertEqual(count("let shieldGateOn = Self.dnsFilteringGateOn", in: api), 2)
        XCTAssertEqual(count("Self.dnsFilteringGateOn", in: api), 2, "no second read of the gate in a connect")
        XCTAssertEqual(count("forKey: ConnectWire.dnsFilteringGateDefaultsKey", in: api), 1)

        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertEqual(count("setSessionShieldGate(config.dialedShieldGate, keyId: config.keyId)", in: vm), 3,
                       "connect, Multi-Hop, and the heartbeat's in-place re-dial (commitRedial, #662; review N1)")
        XCTAssertEqual(count("sessionShieldGate = ", in: vm), 2,
                       "every write goes through setSessionShieldGate, besides the launch's restore")
        let helper = try body(vm, from: "private func setSessionShieldGate(_ gate: Bool?, keyId: String?) {", to: "\n    }\n")
        XCTAssertTrue(helper.contains("sessionShieldGate = gate"))
        XCTAssertTrue(helper.contains("BirdoShieldGate.SessionGateRecord.save(gate: gate, keyId: keyId)"), "M1: persisted with its key")
        // M1: restored at launch, for the key restored just before it.
        let restoreKey = try XCTUnwrap(vm.range(of: "activeKeyId = UserDefaults.standard.string(forKey: Self.lastKeyIdDefaultsKey)"))
        let restoreGate = try XCTUnwrap(vm.range(of: "sessionShieldGate = BirdoShieldGate.SessionGateRecord.restore(keyId: activeKeyId)"))
        XCTAssertLessThan(restoreKey.lowerBound, restoreGate.lowerBound)
        // L2: derived from the table, before the follow-up's own branch.
        XCTAssertTrue(vm.contains("if followUp.sessionIsNewPeer {\n                setSessionShieldGate(ctx.newConfig?.dialedShieldGate, keyId: ctx.newConfig?.keyId)\n            }"))
        XCTAssertEqual(count("setSessionShieldGate(ctx.newConfig?.dialedShieldGate, keyId: ctx.newConfig?.keyId)", in: vm), 1)
        // Cleared with the session, and with its handle.
        XCTAssertTrue(try body(vm, from: "private func resetSessionState() {", to: "\n    }\n")
            .contains("setSessionShieldGate(nil, keyId: nil)"))
        XCTAssertTrue(try body(vm, from: "private func setActiveKeyId(_ keyId: String?) {", to: "\n    }\n")
            .contains("BirdoShieldGate.SessionGateRecord.clear()"))
        // Kept on `.disconnected`: an on-demand re-dial of the same peer is the same session.
        let disconnected = try body(vm, from: "case .disconnected, .invalid:", to: "case .disconnecting:")
        XCTAssertFalse(disconnected.contains("ShieldGate"))
        XCTAssertFalse(disconnected.contains("resetSessionState()"))

        let view = try source("iosApp/Views/VpnSettingsView.swift")
        XCTAssertTrue(view.contains("customDns: settingsVM.customDnsEnabled,"), "L3: the row knows Custom DNS")
        XCTAssertTrue(view.contains("sessionGate: vpnVM.isConnected ? vpnVM.sessionShieldGate : nil"))
        XCTAssertTrue(view.contains("? BirdoShieldGate.nextConnectNotice : nil"))
        let settings = try source("iosApp/ViewModels/SettingsViewModel.swift")
        let fetch = try XCTUnwrap(
            settings.components(separatedBy: "func refreshClientConfig() async {").dropFirst().first?
                .components(separatedBy: "\n    }\n").first
        )
        XCTAssertTrue(fetch.contains("ConnectWire.dnsFilteringGateDefaultsKey"), "the fetch keeps the gate for the next dial")
        XCTAssertFalse(fetch.contains("requestSettingsReapply"), "a fetched gate never re-dials (owner 2026-11-20)")
    }

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/BirdoShieldGateTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }
}
