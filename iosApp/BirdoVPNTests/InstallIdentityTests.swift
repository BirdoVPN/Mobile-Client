import XCTest

/// MR-1726 — pins `InstallIdentity.checkOnLaunch`, the first-run sentinel that
/// makes the Apple session and device identity per install (Android parity),
/// and `LocalSignOut.wipe`, what a sign-out removes.
///
/// The keychain outlives the app, so before this a reinstall picked up the
/// previous install's session, `device_id` and `anonymous_id`. The store here
/// is an in-memory stand-in for `KeychainService` (which conforms in the app)
/// and the defaults are a throwaway suite, so nothing touches a real keychain.
/// The files of `InstallProof` are real ones, in a folder of their own.
final class InstallIdentityTests: XCTestCase {

    private final class MemoryStore: InstallIdentityStore {
        var deviceId: String?
        var anonymousId: String?
        var keptNumber: String?
        var accessToken: String?
        var refreshToken: String?
        var failWrites = false
        var ignoreClears = false
        var ignoreSessionClears = false
        private(set) var writes = 0

        init(deviceId: String? = nil, anonymousId: String? = nil,
             accessToken: String? = nil, refreshToken: String? = nil) {
            self.deviceId = deviceId
            self.anonymousId = anonymousId
            self.accessToken = accessToken
            self.refreshToken = refreshToken
        }

        var hasSession: Bool { accessToken != nil || refreshToken != nil }

        func clearSession() {
            guard !ignoreSessionClears else { return }
            accessToken = nil
            refreshToken = nil
        }

        /// Delete-then-add, as `KeychainService.write` is: a failed write
        /// leaves NO id, not the old one.
        func saveDeviceId(_ id: String) -> Bool {
            writes += 1
            deviceId = nil
            guard !failWrites else { return false }
            deviceId = id
            return true
        }

        /// Delete-then-add, like `saveDeviceId`.
        func saveAnonymousId(_ id: String) -> Bool {
            writes += 1
            anonymousId = nil
            guard !failWrites else { return false }
            anonymousId = id
            return true
        }

        func clearAnonymousId() {
            if !ignoreClears { anonymousId = nil }
        }

        var hasKeptNumber: Bool { keptNumber != nil }

        func clearKeptNumber() {
            if !ignoreClears { keptNumber = nil }
        }
    }

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var folder = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUp() {
        super.setUp()
        suiteName = "InstallIdentityTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private let previousDevice = "ios_previous-install-marker"
    private let previousAnonymous = "000000000000000000000001"
    private let freshDevice = "ios_fresh-install-marker"
    private let previousAccess = "access-aaaa"
    private let previousRefresh = "refresh-aaaa"

    /// A previous install that was signed in: session, device id, account number.
    private func signedInLeftovers() -> MemoryStore {
        MemoryStore(deviceId: previousDevice, anonymousId: previousAnonymous,
                    accessToken: previousAccess, refreshToken: previousRefresh)
    }

    private func check(_ store: MemoryStore, protectedData: Bool = true) -> InstallIdentity.Outcome {
        InstallIdentity.checkOnLaunch(defaults: defaults, store: store, proof: proof,
                                      protectedDataAvailable: protectedData,
                                      mintDeviceId: { self.freshDevice })
    }

    // MARK: - Fresh install (no sentinel, no record of an earlier launch)

    func testAFreshInstallStartsSignedOutWithANewDeviceId() {
        // Owner, 2026-10-14: "sign out on reinstall", as Android's does.
        let store = signedInLeftovers()
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertFalse(store.hasSession, "a reinstall inherited the previous install's session")
        XCTAssertNil(store.accessToken)
        XCTAssertNil(store.refreshToken)
        XCTAssertEqual(store.deviceId, freshDevice)
        XCTAssertNil(store.anonymousId)
        XCTAssertTrue(defaults.bool(forKey: InstallIdentity.sentinelKey))
    }

    func testOnlyALeftoverSessionIsStillSignedOut() {
        // A refresh token alone is a live session (AuthViewModel's cold start
        // treats either token as one).
        let store = MemoryStore(refreshToken: previousRefresh)
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertFalse(store.hasSession)
        XCTAssertEqual(store.writes, 0, "no device id was left, so none is minted here")
    }

    func testASessionThatWillNotClearChangesNothingElseAndRetries() {
        // A live session must never be left running under a new device id.
        let store = signedInLeftovers()
        store.ignoreSessionClears = true
        XCTAssertEqual(check(store), .cleanupIncomplete)
        XCTAssertEqual(store.deviceId, previousDevice)
        XCTAssertEqual(store.anonymousId, previousAnonymous)
        XCTAssertEqual(store.writes, 0)
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.sentinelKey))
    }

    func testAFreshInstallDiscardsAPreviousInstallsIdentity() {
        let store = MemoryStore(deviceId: previousDevice, anonymousId: previousAnonymous)
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertEqual(store.deviceId, freshDevice, "the previous install's device id survived a reinstall")
        XCTAssertNil(store.anonymousId, "the previous install's anonymous account number survived a reinstall")
        XCTAssertTrue(defaults.bool(forKey: InstallIdentity.sentinelKey))
    }

    func testOnlyALeftoverAnonymousIdIsStillDiscarded() {
        let store = MemoryStore(anonymousId: previousAnonymous)
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertNil(store.anonymousId)
        // No device id was left, so none is minted here: APIClient mints on
        // first use, exactly as on any fresh install.
        XCTAssertNil(store.deviceId)
        XCTAssertEqual(store.writes, 0)
    }

    func testACleanFreshInstallOnlySetsTheSentinel() {
        let store = MemoryStore()
        XCTAssertEqual(check(store), .freshInstall)
        XCTAssertNil(store.deviceId)
        XCTAssertEqual(store.writes, 0)
        XCTAssertTrue(defaults.bool(forKey: InstallIdentity.sentinelKey))
    }

    // MARK: - Later launches and upgrades keep the identity

    func testTheCheckRunsOncePerInstall() {
        let store = MemoryStore(deviceId: previousDevice)
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        // A later launch, with the identity this install now owns.
        XCTAssertEqual(check(store), .alreadyChecked)
        XCTAssertEqual(store.deviceId, freshDevice)
        XCTAssertEqual(store.writes, 1)
    }

    func testAnUpgradeFromABuildWithoutTheSentinelKeepsItsIdentity() {
        // Android's migration rule: nobody's device row changes on upgrade. An
        // older build of THIS install wrote the consent record on its first
        // screen; that, not the sentinel, is what marks it as already run.
        for key in InstallIdentity.earlierLaunchKeys {
            let suite = "InstallIdentityTests.upgrade.\(UUID().uuidString)"
            guard let upgraded = UserDefaults(suiteName: suite) else { return XCTFail("no suite") }
            defer { upgraded.removePersistentDomain(forName: suite) }
            upgraded.set(key == ConsentRecord.versionKey ? 2 : true, forKey: key)
            let store = signedInLeftovers()
            let outcome = InstallIdentity.checkOnLaunch(defaults: upgraded, store: store, proof: proof,
                                                        protectedDataAvailable: true,
                                                        mintDeviceId: { self.freshDevice })
            XCTAssertEqual(outcome, .upgradeKeptIdentity, key)
            XCTAssertEqual(store.accessToken, previousAccess, "an upgrade signed the user out (\(key))")
            XCTAssertEqual(store.refreshToken, previousRefresh, key)
            XCTAssertEqual(store.deviceId, previousDevice, "an upgrade rotated the device id (\(key))")
            XCTAssertEqual(store.anonymousId, previousAnonymous, key)
            XCTAssertTrue(upgraded.bool(forKey: InstallIdentity.sentinelKey), key)
        }
        XCTAssertEqual(Set(InstallIdentity.earlierLaunchKeys),
                       [ConsentRecord.acceptedKey, ConsentRecord.versionKey, ConsentRecord.deferredKey])
    }

    func testADeferredConsentStillCountsAsAnEarlierLaunch() {
        // "Not now" writes accepted=false — the key is PRESENT with a false
        // value, which must still read as "this install has run".
        ConsentRecord.recordDeferral(in: defaults)
        let store = MemoryStore(deviceId: previousDevice)
        XCTAssertEqual(check(store), .upgradeKeptIdentity)
        XCTAssertEqual(store.deviceId, previousDevice)
    }

    // MARK: - Nothing is decided when it cannot be done safely

    func testNothingHappensBeforeTheFirstUnlock() {
        let store = signedInLeftovers()
        XCTAssertEqual(check(store, protectedData: false), .retryNextLaunch)
        XCTAssertTrue(store.hasSession, "signed out before the first unlock, on data that could not be read")
        XCTAssertEqual(store.deviceId, previousDevice)
        XCTAssertEqual(store.anonymousId, previousAnonymous)
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.sentinelKey))
    }

    func testAFailedDeviceIdWriteNeverKeepsTheOldIdAndIsFinishedLater() {
        let store = MemoryStore(deviceId: previousDevice, anonymousId: previousAnonymous)
        store.failWrites = true
        XCTAssertEqual(check(store), .cleanupIncomplete)
        // Delete-then-add: nothing of the previous install's id is left, and
        // APIClient would mint a fresh one on first use.
        XCTAssertNil(store.deviceId)
        XCTAssertEqual(store.anonymousId, previousAnonymous, "the clean-up stops at the failure")
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.sentinelKey))
        XCTAssertTrue(defaults.bool(forKey: InstallIdentity.pendingKey))
        store.failWrites = false
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertNil(store.anonymousId)
        XCTAssertNotEqual(store.deviceId, previousDevice)
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.pendingKey))
    }

    func testAnAnonymousIdThatWillNotClearIsRetried() {
        let store = MemoryStore(anonymousId: previousAnonymous)
        store.ignoreClears = true
        XCTAssertEqual(check(store), .cleanupIncomplete)
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.sentinelKey))
    }

    func testAPreviousInstallsKeptNumberGoesToo() {
        let store = MemoryStore()
        store.keptNumber = previousAnonymous
        store.ignoreClears = true
        XCTAssertEqual(check(store), .cleanupIncomplete)
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.sentinelKey))
        store.ignoreClears = false
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertFalse(store.hasKeptNumber, "the previous install's account number survived a reinstall")
        // This install's own stays, at every start and after a sign-out.
        store.keptNumber = previousAnonymous
        XCTAssertEqual(check(store), .alreadyChecked)
        LocalSignOut.wipe(store)
        XCTAssertTrue(store.hasKeptNumber)
    }

    // MARK: - An unfinished clean-up survives the consent screen (review M1)

    func testAnUnfinishedCleanUpIsFinishedEvenAfterConsentIsGiven() {
        // The clean-up fails, the user answers the consent screen in that same
        // launch, and the next launch must not read that consent as an upgrade
        // — which kept the previous install's session and identity for good.
        let store = signedInLeftovers()
        store.ignoreSessionClears = true
        let first = check(store)
        XCTAssertEqual(first, .cleanupIncomplete)
        XCTAssertTrue(first.storedSessionUnusable,
                      "the first launch would run signed in as the previous install's account")
        XCTAssertTrue(defaults.bool(forKey: InstallIdentity.pendingKey))

        ConsentRecord.recordAcceptance(in: defaults)
        store.ignoreSessionClears = false

        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertFalse(store.hasSession)
        XCTAssertEqual(store.deviceId, freshDevice)
        XCTAssertNil(store.anonymousId)
        XCTAssertTrue(defaults.bool(forKey: InstallIdentity.sentinelKey))
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.pendingKey))
        XCTAssertEqual(check(store), .alreadyChecked)
    }

    func testADeviceIdFailureFollowedByConsentIsStillFinished() {
        let store = MemoryStore(deviceId: previousDevice, anonymousId: previousAnonymous)
        store.failWrites = true
        XCTAssertEqual(check(store), .cleanupIncomplete)
        ConsentRecord.recordDeferral(in: defaults)
        store.failWrites = false
        XCTAssertEqual(check(store), .discardedPreviousInstall,
                       "a \"Not now\" given after a failed clean-up was read as an upgrade")
        XCTAssertNil(store.anonymousId)
    }

    func testOnlyAnUnfinishedCleanUpMakesTheStoredSessionUnusable() {
        let others: [InstallIdentity.Outcome] = [.alreadyChecked, .upgradeKeptIdentity, .freshInstall,
                                                 .discardedPreviousInstall, .retryNextLaunch]
        for outcome in others {
            XCTAssertFalse(outcome.storedSessionUnusable, "\(outcome)")
        }
        XCTAssertTrue(InstallIdentity.Outcome.cleanupIncomplete.storedSessionUnusable)
    }

    func testAnUpgradeIsNeverMarkedPending() {
        ConsentRecord.recordAcceptance(in: defaults)
        let store = signedInLeftovers()
        XCTAssertEqual(check(store), .upgradeKeptIdentity)
        XCTAssertFalse(defaults.bool(forKey: InstallIdentity.pendingKey))
        XCTAssertTrue(store.hasSession)
    }

    // MARK: - Settings that say nothing (InstallProof)

    private var proof: InstallProof {
        InstallProof(mark: folder.appendingPathComponent("support/install-mark"),
                     settings: folder.appendingPathComponent("app.plist"))
    }

    private var markIsThere: Bool {
        proof.mark.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// The settings answer with nothing, as those of a new install do.
    private func emptyTheSettings() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The app's settings as they lie on the disk.
    private func writeSettingsFile(_ values: [String: Any],
                                   format: PropertyListSerialization.PropertyListFormat = .binary) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: format, options: 0)
        try data.write(to: XCTUnwrap(proof.settings))
    }

    private func assertNothingChanges(_ message: String, line: UInt = #line) {
        let signedIn = signedInLeftovers()
        XCTAssertEqual(check(signedIn), .retryNextLaunch, message, line: line)
        XCTAssertEqual([signedIn.accessToken, signedIn.refreshToken, signedIn.deviceId, signedIn.anonymousId],
                       [previousAccess, previousRefresh, previousDevice, previousAnonymous], message, line: line)
        // Signed out, with the number of the last account.
        let signedOut = MemoryStore(deviceId: previousDevice)
        signedOut.keptNumber = previousAnonymous
        XCTAssertEqual(check(signedOut), .retryNextLaunch, message, line: line)
        XCTAssertEqual([signedOut.keptNumber, signedOut.deviceId], [previousAnonymous, previousDevice],
                       message, line: line)
        for key in [InstallIdentity.sentinelKey, InstallIdentity.pendingKey] {
            XCTAssertNil(defaults.object(forKey: key), "\(message): \(key)", line: line)
        }
    }

    func testWithTheMarkOnTheDiskEmptySettingsRemoveNothing() {
        XCTAssertEqual(check(MemoryStore()), .freshInstall)
        emptyTheSettings()
        for start in 1...3 { assertNothingChanges("start \(start)") }
        // The settings answer again.
        defaults.set(true, forKey: InstallIdentity.sentinelKey)
        XCTAssertEqual(check(signedInLeftovers()), .alreadyChecked)
    }

    /// The first start of the build that brings the mark has none yet.
    func testWithoutAMarkTheContentOfTheSettingsFileDecides() throws {
        for format in [PropertyListSerialization.PropertyListFormat.binary, .xml] {
            try writeSettingsFile([InstallIdentity.sentinelKey: true, "other": 1], format: format)
            assertNothingChanges("the check has run")
            XCTAssertFalse(markIsThere)
        }
        for key in InstallIdentity.earlierLaunchKeys {
            try writeSettingsFile([key: false])
            assertNothingChanges(key)
        }
        // Its being there is no proof: other code writes settings too.
        try writeSettingsFile(["AppleLanguages": ["en"], InstallIdentity.sentinelKey: false])
        let store = signedInLeftovers()
        XCTAssertEqual(check(store), .discardedPreviousInstall)
        XCTAssertFalse(store.hasSession)
    }

    func testOnlyNoSuchFileCountsAsANo() throws {
        let files = FileManager.default
        let settings = try XCTUnwrap(proof.settings), mark = try XCTUnwrap(proof.mark)
        // A folder in its place cannot be read as a file.
        try files.createDirectory(at: settings, withIntermediateDirectories: true)
        assertNothingChanges("settings that cannot be read")
        try files.removeItem(at: settings)
        try Data("no settings".utf8).write(to: settings)
        assertNothingChanges("settings that make no sense")
        try files.removeItem(at: settings)
        try files.createDirectory(at: mark, withIntermediateDirectories: true)
        assertNothingChanges("a mark that cannot be read")
        try files.removeItem(at: mark)
        XCTAssertTrue(InstallProof(mark: nil, settings: settings).ranBefore)
        XCTAssertTrue(InstallProof(mark: mark, settings: nil).ranBefore)
        XCTAssertFalse(proof.ranBefore)
        XCTAssertEqual(check(signedInLeftovers()), .discardedPreviousInstall)
    }

    func testTheMarkIsLeftOnlyWhenTheCheckEndedWell() throws {
        XCTAssertEqual(check(signedInLeftovers(), protectedData: false), .retryNextLaunch)
        XCTAssertFalse(markIsThere)
        let stuck = signedInLeftovers()
        stuck.ignoreSessionClears = true
        XCTAssertEqual(check(stuck), .cleanupIncomplete)
        XCTAssertFalse(markIsThere, "a clean-up that is not finished left the mark")

        let mark = try XCTUnwrap(proof.mark)
        let ends: [(InstallIdentity.Outcome, () -> MemoryStore)] = [
            (.discardedPreviousInstall, { self.signedInLeftovers() }),
            (.freshInstall, { MemoryStore() }),
            (.upgradeKeptIdentity, {
                ConsentRecord.recordAcceptance(in: self.defaults)
                return self.signedInLeftovers()
            }),
            (.alreadyChecked, {
                self.defaults.set(true, forKey: InstallIdentity.sentinelKey)
                return self.signedInLeftovers()
            }),
        ]
        for (outcome, start) in ends {
            emptyTheSettings()
            try? FileManager.default.removeItem(at: mark)
            XCTAssertEqual(check(start()), outcome)
            XCTAssertEqual(try Data(contentsOf: mark), Data(), "\(outcome)")
            let values = try URL(fileURLWithPath: mark.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, "\(outcome)")
        }
    }

    /// Whatever the settings say at the next start, the previous install's session stays unused.
    func testACleanUpThatStoppedHalfWayIsFinishedAtTheNextStart() throws {
        for settingsAnswer in [true, false] {
            emptyTheSettings()
            let store = signedInLeftovers()
            store.ignoreSessionClears = true
            let first = check(store)
            XCTAssertEqual(first, .cleanupIncomplete)
            XCTAssertTrue(first.storedSessionUnusable)
            XCTAssertFalse(markIsThere)
            // The consent screen was answered in that launch.
            ConsentRecord.recordAcceptance(in: defaults)
            if !settingsAnswer {
                try writeSettingsFile([InstallIdentity.pendingKey: true, ConsentRecord.acceptedKey: true,
                                       ConsentRecord.versionKey: 2])
                emptyTheSettings()
            }
            store.ignoreSessionClears = false
            XCTAssertEqual(check(store), .discardedPreviousInstall, "settings answer: \(settingsAnswer)")
            XCTAssertFalse(store.hasSession)
            XCTAssertNil(store.anonymousId)
            XCTAssertEqual(store.deviceId, freshDevice)
            XCTAssertTrue(markIsThere)
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// Both lie in the app's own container, and the app asks for them.
    func testTheAppAsksForItsOwnFiles() throws {
        let own = InstallProof.ofThisApp()
        let library = try XCTUnwrap(FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first).path
        XCTAssertEqual(own.mark?.path, library + "/Application Support/BirdoVPN/install-mark")
        XCTAssertEqual(own.settings?.path, Bundle.main.bundleIdentifier.map { library + "/Preferences/\($0).plist" })
        #if os(iOS)
        XCTAssertTrue(FileSpentRefreshFence.writeOptions.contains(.noFileProtection))
        #endif
        // .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let auth = try String(contentsOf: root.appendingPathComponent("iosApp/ViewModels/AuthViewModel.swift"),
                              encoding: .utf8)
        XCTAssertEqual(auth.components(separatedBy: "proof: .ofThisApp(),").count, 2)
    }

    // MARK: - Sign-out (LocalSignOut.wipe)

    func testSignOutDropsTheSessionAndTheAccountNumberAndKeepsTheDeviceId() {
        // Android's TokenManager.clearAll() drops the pending anonymous id too;
        // iOS kept it, and the anonymous-create path could show it as a NEW
        // account's number.
        let store = signedInLeftovers()
        LocalSignOut.wipe(store)
        XCTAssertFalse(store.hasSession)
        XCTAssertNil(store.anonymousId, "the account number outlived the sign-out")
        XCTAssertEqual(store.deviceId, previousDevice, "sign-out rotated the device id (Android keeps it)")
        XCTAssertEqual(store.writes, 0)
    }

    // MARK: - #485 review: no number outlives its account (AnonymousNumberRecord)

    private let newAnonymous = "000000000000000000000002"

    func testAnAnonymousSignInWithNoNumberKeepsNoOldNumber() {
        // A registration that did not return the new number: the old code
        // kept the previous account's, and the save step showed it as new.
        let store = MemoryStore(anonymousId: previousAnonymous)
        AnonymousNumberRecord.recordSignIn(anonymous: true, number: nil, in: store)
        XCTAssertNil(store.anonymousId, "a previous account's number survived into a new anonymous account")
    }

    func testAnAnonymousSignInRecordsThisAccountsNumber() {
        let store = MemoryStore(anonymousId: previousAnonymous)
        AnonymousNumberRecord.recordSignIn(anonymous: true, number: newAnonymous, in: store)
        XCTAssertEqual(store.anonymousId, newAnonymous)
    }

    func testAnyOtherSignInDropsTheNumber() {
        let store = MemoryStore(anonymousId: previousAnonymous)
        AnonymousNumberRecord.recordSignIn(anonymous: false, number: newAnonymous, in: store)
        XCTAssertNil(store.anonymousId)
    }

    func testTheProfileCorrectsTheStoredNumber() {
        let store = MemoryStore(anonymousId: previousAnonymous)
        AnonymousNumberRecord.recordProfile(isAnonymous: true, number: newAnonymous, in: store)
        XCTAssertEqual(store.anonymousId, newAnonymous)
        // An anonymous profile with no number leaves this sign-in's.
        AnonymousNumberRecord.recordProfile(isAnonymous: true, number: nil, in: store)
        XCTAssertEqual(store.anonymousId, newAnonymous)
        // A profile that is not anonymous keeps none.
        AnonymousNumberRecord.recordProfile(isAnonymous: false, number: nil, in: store)
        XCTAssertNil(store.anonymousId)
    }

    // MARK: - The minted id

    func testTheMintedIdIsRandomAndKeepsTheIosForm() {
        let a = InstallIdentity.mintDeviceId(), b = InstallIdentity.mintDeviceId()
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix("ios_"))
        XCTAssertEqual(a.count, 4 + 32)
        XCTAssertNil(a.dropFirst(4).first { !$0.isHexDigit })
    }
}
