import Security
import XCTest

/// The account number of an anonymous account whose sign-in ran out stays on this device, the
/// sheet offers it, and no tap makes a new account by itself meanwhile. `KeptNumber.swift`
/// holds the rules and is run here over a keychain in memory; the view model and the views
/// cannot be compiled into this bundle, so their source is read.
final class KeptNumberTests: XCTestCase {

    private let number = "123456789012345678901234"
    private let other = "000000000000000000000002"
    private let mask = "********************1234"

    private func device(_ number: String? = nil, kept: String? = nil) -> MemoryKeychain {
        MemoryKeychain(access: nil, refresh: nil, anonymousId: number.map { Data($0.utf8) },
                       kept: kept.map { Data($0.utf8) })
    }

    private func text(_ data: Data?) -> String? {
        data.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - The rules

    func testTheNumberMovesIntoAnItemOfItsOwn() {
        let phone = device(number)
        for start in 1...3 {
            XCTAssertEqual(KeptNumber.keep(in: phone), number, "start \(start)")
            XCTAssertEqual(phone.pair, device(kept: number).pair, "start \(start)")
        }
        // A kill after any change finds it in one place or the other.
        for state in phone.states {
            XCTAssertTrue(text(state.anonymousId) == number || text(state.kept) == number, "\(state)")
        }
        XCTAssertEqual(KeptNumber.keep(in: device(other, kept: number)), other, "the last account counts")
        XCTAssertNil(KeptNumber.keep(in: device()))
    }

    func testAKeychainThatRefusesLosesNothing() {
        for isSilent in [true, false] {
            let phone = device(number)
            phone.dropsWrites = isSilent ? [.keptAnonymousId] : []
            phone.fails = { item, _ in item == .keptAnonymousId && !isSilent }
            XCTAssertEqual(KeptNumber.keep(in: phone), number)
            XCTAssertFalse(KeptNumber.put(number, in: phone))
            XCTAssertEqual(phone.pair, device(number).pair, "the only copy is gone")
            // The next start moves it.
            phone.dropsWrites = []
            phone.fails = { _, _ in false }
            XCTAssertEqual(KeptNumber.keep(in: phone), number)
            XCTAssertEqual(phone.pair, device(kept: number).pair)
        }
        let locked = device(number)
        locked.failLookups = true
        XCTAssertNil(KeptNumber.keep(in: locked))
        XCTAssertEqual(locked.pair, device(number).pair)
    }

    func testOnlyAWholeNumberIsOffered() {
        for broken in ["", "12345678901234567890123", "1234567890123456789012345", mask, "not a number"] {
            XCTAssertNil(KeptNumber.keep(in: device(broken)), broken)
            XCTAssertNil(KeptNumber.keep(in: device(kept: broken)), broken)
            XCTAssertEqual(KeptNumber.keep(in: device(broken, kept: number)), number, broken)
        }
        XCTAssertEqual(KeptNumber.keep(in: device("1234 5678 9012 3456 7890 1234")), number)
    }

    /// A phone that was updated while it was signed in, and whose sign-in then ran out.
    func testEveryStartOffersItUntilSomebodySignsIn() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ends = now.addingTimeInterval(30 * 86_400).timeIntervalSince1970
        let body = Data("{\"sub\":\"a\",\"exp\":\(Int(ends))}".utf8).base64EncodedString()
        let token = Data("e30.\(body.replacingOccurrences(of: "=", with: "")).x".utf8)
        let phone = MemoryKeychain(access: token, refresh: token, anonymousId: Data(number.utf8))
        let vault = SessionTokenVault(fence: MemoryFence())
        // What a start does with it (testAStartKeepsTheNumber reads the app's own code).
        func start(day: Double) -> String? {
            let found = StoredSignIn.of(access: phone.hostLookup(.accessToken), refresh: phone.hostLookup(.refreshToken),
                                        refreshIsSpent: vault.storedRefreshTokenIsSpent,
                                        now: now.addingTimeInterval(day * 86_400))
            guard found == .nothing || found == .ranOut else { return nil }
            defer { vault.clear(in: phone) }
            return KeptNumber.keep(in: phone)
        }
        XCTAssertNil(start(day: 29))
        XCTAssertEqual(text(phone.pair.anonymousId), number, "somebody is signed in, and the number is moved")
        for day in [31.0, 31, 32, 400] {
            XCTAssertEqual(start(day: day), number, "day \(day)")
            XCTAssertEqual(phone.pair, device(kept: number).pair, "day \(day)")
        }
        KeptNumber.signedIn(isAnonymous: false, in: phone)
        XCTAssertNil(start(day: 401))
    }

    func testASignInTakesItAwayOnceThatAccountIsStored() {
        let email = device(kept: number)
        KeptNumber.signedIn(isAnonymous: false, in: email)
        XCTAssertEqual(email.pair, device().pair)
        for stored in [nil, "", mask] {
            let phone = device(stored, kept: number)
            KeptNumber.signedIn(isAnonymous: true, in: phone)
            XCTAssertEqual(phone.pair, device(stored, kept: number).pair, stored ?? "none")
        }
        let phone = device(other, kept: number)
        KeptNumber.signedIn(isAnonymous: true, in: phone)
        XCTAssertEqual(phone.pair, device(other).pair)
    }

    /// Killed after any write of the sign-in to a new anonymous account, the phone still holds
    /// the old number, or the new account with its number.
    func testAKillDuringASignInLeavesOneOfTheTwoNumbers() {
        let phone = device(kept: number)
        func save(_ store: MemoryKeychain) -> Bool {
            SessionTokenVault(fence: MemoryFence()).save(accessToken: Data("a".utf8), refreshToken: Data("r".utf8),
                                                         email: nil, in: store)
        }
        XCTAssertTrue(save(phone))
        XCTAssertTrue(phone.replaceHostData(Data(other.utf8), for: .anonymousId))
        KeptNumber.signedIn(isAnonymous: true, in: phone)
        XCTAssertGreaterThanOrEqual(phone.states.count, 4)
        for state in phone.states {
            XCTAssertTrue(text(state.kept) == number || (text(state.anonymousId) == other && state.refresh != nil), "\(state)")
        }
        XCTAssertNil(phone.pair.kept)

        let refused = device(kept: number)
        refused.fails = { _, _ in true }
        XCTAssertFalse(save(refused))
        XCTAssertEqual(refused.pair, device(kept: number).pair, "a sign-in that was not stored takes the number")
    }

    func testNoNewAccountIsAllowedWhileANumberIsStored() {
        for found in [StoredSignIn.nothing, .ended] {
            XCTAssertEqual(KeptNumber.newAccount(after: found, in: device()), .allowed)
            XCTAssertEqual(KeptNumber.newAccount(after: found, in: device(mask)), .allowed)
            for phone in [device(number), device(kept: number), device(number, kept: other)] {
                XCTAssertEqual(KeptNumber.newAccount(after: found, in: phone), .numberIsStored)
            }
            for item in [HostKeychainItem.anonymousId, .keptAnonymousId] {
                let phone = device()
                phone.locked = [item]
                XCTAssertEqual(KeptNumber.newAccount(after: found, in: phone), .unreadable, item.rawValue)
            }
        }
        for found in [StoredSignIn.live, .ranOut, .unreadable] {
            XCTAssertEqual(KeptNumber.newAccount(after: found, in: device()), .unreadable, "\(found)")
        }
    }

    /// Only on this device: never in iCloud, and in no backup that another device can open. The
    /// tunnel extension cannot read it.
    func testTheNumberNeverLeavesThisDevice() {
        let item = HostKeychainItem.keptAnonymousId
        XCTAssertEqual([item.service, item.account], ["app.birdo.vpn", "kept_anonymous_id"])
        let added = KeychainItemQuery.newItem(Data(number.utf8), service: item.service, account: item.account,
                                              group: nil) as NSDictionary
        XCTAssertEqual(added[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(added[kSecAttrSynchronizable as String] as? Bool, false)
    }

    func testTheWords() {
        XCTAssertEqual(KeptNumber.note, "This device still keeps the number of your last account. "
            + "If you sign in to another account, that number is removed. Write it down first if you want to use it again.")
        XCTAssertEqual(KeptNumber.question, "Create a new account?")
        XCTAssertEqual(KeptNumber.warning, "This device still keeps the number of your last account. "
            + "A new account takes its place, and the old number is then gone from this device. "
            + "Write it down first if you want to use that account again.")
        XCTAssertEqual(KeptNumber.unreadable, "BirdoVPN could not read its data on this device, so no account was created. "
            + "Close the app and open it again.")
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

    /// It is written with the attributes that testTheNumberNeverLeavesThisDevice reads.
    func testTheNumberIsWrittenLikeTheTokens() throws {
        let keychain = try code("iosApp/Services/KeychainService.swift")
        let write = try member("func replaceHostData(_ data: Data, for item: HostKeychainItem) -> Bool {", in: keychain)
        XCTAssertTrue(write.contains("HostOnlyKeychain.replace(data, item, placement: hostPlacement, store: self)"))
        let replace = try member("func replace(_ data: Data, service: String, account: String, group: String?) -> Bool {",
                                 in: keychain)
        XCTAssertTrue(replace.contains("KeychainItemQuery.replace(data, service: service, account: account, group: group)"))
    }

    /// Moved before the tokens go. A sign-in that ended for another reason leaves no number.
    func testAStartKeepsTheNumber() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let end = try member("private func endStoredSignIn() {", in: auth)
        assertInOrder(["case .live, .unreadable: return",
                       "case .nothing: keptNumber = KeptNumber.keep(in: keychain) return",
                       "case .ranOut: break case .ended: keychain.clearAnonymousId() }",
                       "keptNumber = KeptNumber.keep(in: keychain)", "keychain.clearSignIn() }"], in: end)
        XCTAssertEqual(count("keptNumber = KeptNumber.keep(in: keychain)", in: auth), 4)
        XCTAssertEqual(count("keptNumber = nil", in: auth), 3, "something else than a sign-in or a confirmed deletion forgets it")
    }

    /// Both ways a 401 ends the session. The number is stored before the sign-out takes it, and
    /// once more after it. A second 401 finds no session and changes nothing. A 401 that may come
    /// from a lost answer of ours keeps it too, and during a deletion every 401 that cannot be its work.
    func testA401AfterTheLastDayKeepsTheNumber() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let first = try member("func logoutIfUnauthorized(_ error: Error) -> Bool {", in: auth)
        assertInOrder(["api.mayEndStoredSession(", "keepingExpiredNumber { completeLocalLogout() }"], in: first)
        let second = try member("func logoutAfterUnauthorized() {", in: auth)
        XCTAssertTrue(second.contains("keepingExpiredNumber { logout() }"))
        XCTAssertEqual(count("keepingExpiredNumber {", in: auth), 2)
        let keeping = try member("private func keepingExpiredNumber(_ signOut: () -> Void) {", in: auth)
        assertInOrder(["let ranOut = !isDeleting && storedSignIn(at: Date().addingTimeInterval(86_400)) == .ranOut",
                       "let isNotErased = isDeleting && !api.mayMeanErased(storedRefreshToken: keychain.refreshToken)",
                       "keepingNumber(if: ranOut || isNotErased || api.endedInDoubt(storedRefreshToken: keychain.refreshToken), signOut) }"],
                      in: keeping)
        let keeps = try member("private func keepingNumber(if stays: Bool, _ signOut: () -> Void) {", in: auth)
        assertInOrder(["{ if stays { keptNumber = KeptNumber.keep(in: keychain) } signOut()",
                       "if stays, let keptNumber { KeptNumber.put(keptNumber, in: keychain) } }"], in: keeps)
        // And the sign-out after a deletion that may have gone through.
        XCTAssertEqual(count("keepingNumber(if: true) { completeLocalLogout() }", in: auth), 1)
        let stored = try member("private func storedSignIn(at moment: Date = Date()) -> StoredSignIn {", in: auth)
        XCTAssertTrue(stored.contains("StoredSignIn.of(access: keychain.hostLookup(.accessToken), refresh: keychain.hostLookup(.refreshToken), refreshIsSpent: keychain.storedRefreshTokenIsSpent, now: moment)"))
    }

    /// Sign out, tapped, neither keeps a number nor removes a kept one. A confirmed deletion leaves none.
    func testASignOutLeavesTheKeptNumberAlone() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let signOut = try member("private func completeLocalLogout() {", in: auth)
        XCTAssertFalse(signOut.contains("eptNumber"))
        let tapped = try member("func logout(releasing release: SignOutRelease? = nil) {", in: auth)
        XCTAssertFalse(tapped.contains("eptNumber"))
        let identity = try code("iosApp/Services/InstallIdentity.swift")
        let wipe = try member("static func wipe(_ store: any InstallIdentityStore) {", in: identity)
        XCTAssertFalse(wipe.contains("eptNumber"))
        let keychain = try code("iosApp/Services/KeychainService.swift")
        for session in ["func clear() {", "func clearSignIn() {"] {
            let cleared = try member(session, in: keychain)
            XCTAssertFalse(cleared.contains("ept"), session)
        }
        let deleted = try member("private func finishConfirmedDeletion(", in: auth)
        assertInOrder(["keychain.clearAnonymousId()", "keychain.clearKeptNumber()", "completeLocalLogout()"], in: deleted)
        // The one of an earlier install goes, also when its clean-up has stopped half way.
        let start = try member("init(api: APIClient = .shared", in: auth)
        XCTAssertTrue(start.contains("if install.storedSessionUnusable { LocalSignOut.wipe(keychain) keychain.clearKeptNumber() }"))
    }

    /// A profile that was asked for before a sign-out and comes after it: its number is not stored
    /// again, and the next tap on Connect offers none.
    func testALateProfileBringsNoNumberBack() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let load = try member("private func loadProfile() async throws {", in: auth)
        assertInOrder(["let asked = sessionEpoch let profile = try await api.fetchProfile()",
                       "guard asked == sessionEpoch else { return } applyProfile(profile) }"], in: load)
        for asks in ["func refreshProfile() async {", "private func hydrateOnColdStart() async {",
                     "func acknowledgeAnonymousId() {"] {
            let body = try member(asks, in: auth)
            XCTAssertTrue(body.contains("loadProfile()"), asks)
            XCTAssertFalse(body.contains("applyProfile("), asks)
        }
        let created = try member("func acknowledgeAnonymousId() {", in: auth)
        assertInOrder(["api.beginSession()", "try? await self?.loadProfile()"], in: created)
        // The third is the sign-in itself, before anybody is signed in.
        XCTAssertEqual(count("applyProfile(", in: auth), 3)
        XCTAssertEqual(count("api.fetchProfile()", in: auth), 3, "another profile that comes late")
        let signOut = try member("private func completeLocalLogout() {", in: auth)
        XCTAssertTrue(signOut.contains("{ sessionEpoch &+= 1"))
    }

    /// Every sign-in goes through one of these, after its tokens are stored.
    func testEverySignInTakesTheNumberAway() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        XCTAssertEqual(count("keychain.save(accessToken:", in: auth), 2, "another way to sign in")
        let complete = try member("private func completeAuthentication(", in: auth)
        assertInOrder(["keychain.save(accessToken:", "case .emailLogin, .sso, .apple:",
                       "KeptNumber.signedIn(isAnonymous: context == .anonymousLogin || context == .anonymousCreate, in: keychain) keptNumber = nil",
                       "api.fetchProfile()"], in: complete)
        let saved = try member("func acknowledgeAnonymousId() {", in: auth)
        assertInOrder(["keychain.save(accessToken:", "guard stored else { usesAnotherNumber = true error = ",
                       "AnonymousNumberRecord.recordSignIn(anonymous: true, number: minted, in: keychain)",
                       "KeptNumber.signedIn(isAnonymous: true, in: keychain) keptNumber = nil"], in: saved)
        let profile = try member("private func applyProfile(_ profile: UserProfile) {", in: auth)
        assertInOrder(["AnonymousNumberRecord.recordProfile(",
                       "KeptNumber.signedIn(isAnonymous: profile.isAnonymous, in: keychain) }"], in: profile)
        XCTAssertEqual(count("KeptNumber.signedIn(", in: auth), 3)
    }

    /// Connect, a tap on a location and every other way ask for the number first. Only a yes in
    /// the alert makes a new account in its place.
    func testNoTapMakesANewAccountByItself() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let tap = try member("func provisionAnonymously(reason: SignInReason = .connect) {", in: auth)
        assertInOrder(["guard createdAnonymousId == nil", "guard !isLoading",
                       "guard keptNumber == nil else { requestSignIn(reason) return }", "guard hasConsented",
                       "createAnonymousAccount() }"], in: tap)
        let create = try member("func createAnonymousAccount(replacingKeptNumber: Bool = false) {", in: auth)
        assertInOrder(["guard !isLoading else { return } guard replacingKeptNumber || mayCreateAccount() else { return } isLoading = true",
                       "api.registerAnonymous()"], in: create)
        XCTAssertEqual(count("api.registerAnonymous()", in: auth), 1)
        let may = try member("private func mayCreateAccount() -> Bool {", in: auth)
        XCTAssertTrue(may.contains("if keptNumber == nil { switch KeptNumber.newAccount(after: storedSignIn(), in: keychain) { case .allowed: return true case .numberIsStored: keptNumber = KeptNumber.keep(in: keychain) case .unreadable: isAutoProvisioning = false error = KeptNumber.unreadable return false } } requestSignIn(signInReason) return false }"))

        let login = try code("iosApp/Views/LoginView.swift")
        let asks = try member("private func createAnonymousAccount() {", in: login)
        assertInOrder(["guard authVM.keptNumber == nil else { asksBeforeNewAccount = true return }",
                       "authVM.createAnonymousAccount() }"], in: asks)
        XCTAssertEqual(count("authVM.createAnonymousAccount(", in: login), 2)
        let part = try member("private var newAnonymousAccount: some View {", in: login)
        assertInOrder(["action: createAnonymousAccount)", "Button(action: createAnonymousAccount) { Text(\"Try again\")",
                       ".alert(KeptNumber.question, isPresented: $asksBeforeNewAccount) { Button(\"Create new account\") { authVM.createAnonymousAccount(replacingKeptNumber: true) } Button(\"Cancel\", role: .cancel) {} } message: { Text(KeptNumber.warning) }"],
                      in: part)
        for screen in ["HomeView", "ServerListView", "ProfileView", "LimitView"] {
            let text = try code("iosApp/Views/\(screen).swift")
            XCTAssertFalse(text.contains("createAnonymousAccount("), screen)
        }
    }

    /// The sheet opens on the number, says why, and says on every tab what a sign-in does to it.
    func testTheSheetOffersTheNumberFirst() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let open = try member("func requestSignIn(_ reason: SignInReason = .generic,", in: auth)
        assertInOrder(["usesAnotherNumber = false",
                       "if let keptNumber { KeptNumber.put(keptNumber, in: keychain) selectedTab = .anonymous }",
                       "error = notice ?? signedOutNotice ?? (keptNumber == nil ? nil : SignedOutNotice.expired)"], in: open)
        let login = try code("iosApp/Views/LoginView.swift")
        let title = try member("private var headlineText: String {", in: login)
        assertInOrder(["&& authVM.keptNumber == nil { return authVM.signInReason.title }", "return \"Welcome Back\""], in: title)
        let tab = try member("private var anonymousTab: some View {", in: login)
        assertInOrder(["if let number = authVM.keptNumber, !authVM.usesAnotherNumber {", "KeptNumberCard(number: number,",
                       "signIn: { signInAnonymously(number) }", "useAnotherNumber: { authVM.usesAnotherNumber = true }",
                       "newAnonymousAccount", "} else { anonymousForms }"], in: tab)
        let sheet = try member("private var content: some View {", in: login)
        assertInOrder(["SegmentedTabs(", "keptNumberNote", "tabWell"], in: sheet)
        let note = try member("private var keptNumberNote: some View {", in: login)
        assertInOrder(["if authVM.keptNumber != nil {", "Text(KeptNumber.note)"], in: note)
        // Home does not promise that Connect makes an account.
        let home = try code("iosApp/Views/HomeView.swift")
        XCTAssertEqual(count("authVM.keptNumber == nil { guestNote }", in: home), 1)
        XCTAssertEqual(count("guestNote }", in: home), 1)
    }

    /// The number is hidden. Showing it, copying it and signing in with it ask for the owner of
    /// the device, and a yes that came before a trip to the background does not count.
    func testTheNumberIsHiddenAndTheOwnerIsAsked() throws {
        let card = try code("iosApp/Views/Components/KeptNumberCard.swift")
        for action in ["copyNumber()", "isShown = true", "signIn()"] {
            XCTAssertEqual(count(action + " }", in: card), 1, action)
        }
        XCTAssertEqual(count("isShown = true", in: card), 1)
        XCTAssertEqual(count("if await ownerSaysYes(to: ", in: card), 3)
        let asked = try member("private func ownerSaysYes(to reason: String) async -> Bool {", in: card)
        assertInOrder(["let asked = epoch", "guard await DeviceOwnerAuth.confirmReveal(reason: reason) else { return false }",
                       "return epoch.stillCurrent(asked) }"], in: asked)
        let body = try member("var body: some View {", in: card)
        assertInOrder(["guard phase == .background else { return }", "epoch.enterBackground()", "isShown = false"], in: body)
        let shown = try member("private var shownNumber: String {", in: card)
        XCTAssertTrue(shown.contains("isShown ? AccountNumberText.grouped(number) : AccountNumberText.masked(number)"))
        XCTAssertEqual(count("Text(shownNumber)", in: card), 1)
        XCTAssertEqual(count("Clipboard.", in: card), count("Clipboard.copySensitive(number)", in: card))
    }
}
