import XCTest

/// What the purchase screen keeps for the signed-in account: the two banners
/// and the refusals of `/link`. `StoreAccountState` (StoreCatalog.swift) holds
/// them; `StoreKitService` needs StoreKit and cannot compile into this bundle,
/// so its use of the state, and ContentView's call at sign-out, are pinned from
/// the source.
///
/// Two faults, both from a review of the purchase code:
///   * a sign-out cleared nothing, so the next account on the device saw the
///     last one's banners, and a transaction refused for the last account was
///     skipped for the next one, without asking the server;
///   * a refusal was shown even where nobody had asked: after the transaction
///     listener or the sweep at sign-in.
final class StoreAccountStateTests: XCTestCase {

    private static let refusals: [StoreLinkRefusal] = [
        .alreadyLinkedToAnotherAccount, .notThePurchaser, .productUnmapped, .jwsInvalid,
        .needsSignIn, .rateLimited, .transient,
    ]

    private static let duplicate = AppleDuplicateBilling(otherSource: "WEB", otherPlan: "OPERATIVE",
                                                         otherPeriodEnd: nil,
                                                         message: "Also billed on the website.")

    // MARK: - Sign-out

    func testASignOutForgetsTheBannersAndTheRefusals() {
        var state = StoreAccountState()
        state.linked(duplicate: Self.duplicate, success: nil, asked: state.session)
        state.refused(.alreadyLinkedToAnotherAccount, originalID: 7, message: "Linked elsewhere.",
                      announce: true, asked: state.session)
        // Everything is there to forget, or the checks below prove nothing.
        XCTAssertEqual(state.duplicateBilling, Self.duplicate)
        XCTAssertEqual(state.notice?.text, "Linked elsewhere.")
        XCTAssertEqual(state.lastRefusalText, "Linked elsewhere.")
        XCTAssertTrue(state.isRefused(7))

        state.signedOut()

        XCTAssertNil(state.duplicateBilling, "the next account sees where the last one is billed")
        XCTAssertNil(state.notice)
        XCTAssertNil(state.lastRefusalText)
        XCTAssertFalse(state.isRefused(7), "the next account's own subscription is skipped")
    }

    /// The request was sent for the account that has left: its answer must not
    /// land on the next one.
    func testAnAnswerThatArrivesAfterTheSignOutRecordsNothing() {
        var state = StoreAccountState()
        let asked = state.session
        state.signedOut()

        state.linked(duplicate: Self.duplicate, success: .success("Active."), asked: asked)
        XCTAssertNil(state.duplicateBilling)
        XCTAssertNil(state.notice)

        state.refused(.alreadyLinkedToAnotherAccount, originalID: 7, message: "Linked elsewhere.",
                      announce: false, asked: asked)
        XCTAssertFalse(state.isRefused(7))
        XCTAssertNil(state.lastRefusalText)
        XCTAssertNil(state.notice)

        state.restored(.info("No purchase to restore."), asked: asked)
        XCTAssertNil(state.notice)

        // The same refusal, asked for by the account that is signed in, counts.
        state.refused(.alreadyLinkedToAnotherAccount, originalID: 7, message: "Linked elsewhere.",
                      announce: false, asked: state.session)
        XCTAssertTrue(state.isRefused(7))
    }

    // MARK: - Refusals: shown only where the user asked

    func testARefusalNobodyAskedAboutShowsNothingAndIsStillRemembered() {
        for refusal in Self.refusals {
            var state = StoreAccountState()
            let before = StoreNotice.info("Your purchase is waiting for approval.")
            state.notice = before

            state.refused(refusal, originalID: 7, message: refusal.fallbackMessage,
                          announce: false, asked: state.session)

            XCTAssertEqual(state.notice, before, "\(refusal): a silent path replaced the notice")
            XCTAssertEqual(state.lastRefusalText, refusal.fallbackMessage, "\(refusal)")
            XCTAssertEqual(state.isRefused(7), refusal.isTerminal, "\(refusal)")
        }
    }

    func testARefusedPurchaseOfTheUsersOwnIsShown() {
        for refusal in Self.refusals {
            var state = StoreAccountState()
            state.refused(refusal, originalID: 7, message: refusal.fallbackMessage,
                          announce: true, asked: state.session)
            XCTAssertEqual(state.notice?.text, refusal.fallbackMessage, "\(refusal)")
            XCTAssertEqual(state.notice?.kind, refusal.isAlarming ? .error : .info, "\(refusal)")
        }
    }

    /// The buyer hears what happened to the payment even if the session ended
    /// while the server was asked.
    func testARefusedPurchaseIsShownEvenAfterTheSessionEnded() {
        var state = StoreAccountState()
        let asked = state.session
        state.signedOut()
        state.refused(.needsSignIn, originalID: 7, message: "Your purchase is safe.", announce: true, asked: asked)
        XCTAssertEqual(state.notice?.text, "Your purchase is safe.")
        XCTAssertNil(state.lastRefusalText)
    }

    func testATransactionThatWasNotSentFollowsTheSameRule() {
        var state = StoreAccountState()
        state.notSent(.error("Not verified."), announce: false)
        XCTAssertNil(state.notice)
        XCTAssertEqual(state.lastRefusalText, "Not verified.")
        state.notSent(.error("Not verified."), announce: true)
        XCTAssertEqual(state.notice?.text, "Not verified.")
    }

    // MARK: - The user's own purchase is always sent and always answered

    /// The subscription was refused at sign-in, silently. The purchase the user
    /// makes on top of it has the same `originalID` and is sent all the same.
    func testTheUsersOwnPurchaseIsSentAlsoAfterARefusal() {
        for refusal in Self.refusals {
            var state = StoreAccountState()
            XCTAssertTrue(state.mayAsk(7, announce: false), "\(refusal)")
            state.refused(refusal, originalID: 7, message: refusal.fallbackMessage,
                          announce: false, asked: state.session)
            XCTAssertTrue(state.mayAsk(7, announce: true), "\(refusal): a payment without a request")
            XCTAssertEqual(state.mayAsk(7, announce: false), !refusal.isTerminal, "\(refusal): silent repeats")
            XCTAssertTrue(state.mayAsk(8, announce: false), "\(refusal): another subscription")
        }
    }

    func testARefusedPurchaseOfTheUsersOwnIsAnsweredOverEveryScreen() {
        for refusal in Self.refusals {
            var state = StoreAccountState()
            state.refused(refusal, originalID: 7, message: refusal.fallbackMessage,
                          announce: false, asked: state.session)
            XCTAssertNil(state.purchaseAnswer, "\(refusal): nobody had asked")

            state.refused(refusal, originalID: 7, message: refusal.messageAfterPayment,
                          announce: true, asked: state.session)
            XCTAssertEqual(state.purchaseAnswer, .afterPayment(refusal.messageAfterPayment), "\(refusal)")
            XCTAssertEqual(state.notice?.text, refusal.messageAfterPayment, "\(refusal): the banner says the same")
        }
    }

    func testAPurchaseThatWasNotSentIsAnsweredToo() {
        var state = StoreAccountState()
        state.notSent(.error("Not verified."), announce: false)
        XCTAssertNil(state.purchaseAnswer)
        state.notSent(.error("Not verified."), announce: true)
        XCTAssertEqual(state.purchaseAnswer, .afterPayment("Not verified."))
    }

    /// The buyer reads it also when the session ended in between; the next
    /// account does not.
    func testTheAnswerOutlivesALateRefusalButNotTheSignOut() {
        var state = StoreAccountState()
        let asked = state.session
        state.signedOut()
        state.refused(.transient, originalID: 7, message: "Not confirmed yet.", announce: true, asked: asked)
        XCTAssertEqual(state.purchaseAnswer, .afterPayment("Not confirmed yet."))
        state.signedOut()
        XCTAssertNil(state.purchaseAnswer)
    }

    // MARK: - What stays as it was

    func testAnAcceptedPurchaseShowsItsMessageAndClearsTheLastRefusal() {
        var state = StoreAccountState()
        state.refused(.transient, originalID: 7, message: "Not confirmed yet.", announce: false, asked: state.session)
        state.linked(duplicate: nil, success: .success("Active."), asked: state.session)
        XCTAssertEqual(state.notice?.kind, .success)
        XCTAssertNil(state.lastRefusalText)

        // A silent link keeps the duplicate-billing card and adds no notice.
        var silent = StoreAccountState()
        silent.linked(duplicate: Self.duplicate, success: nil, asked: silent.session)
        silent.linked(duplicate: nil, success: nil, asked: silent.session)
        XCTAssertEqual(silent.duplicateBilling, Self.duplicate, "about money: it stays until dismissed")
        XCTAssertNil(silent.notice)
    }

    func testRestoreAsksAgainAboutARefusedTransaction() {
        var state = StoreAccountState()
        state.refused(.productUnmapped, originalID: 7, message: "Unknown.", announce: false, asked: state.session)
        XCTAssertTrue(state.isRefused(7))
        state.forgetRefusals()
        XCTAssertFalse(state.isRefused(7))
    }

    // MARK: - Where it is wired (source pins)

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/StoreAccountStateTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        return SwiftSourceScan.code(text)
    }

    func testTheSignOutInContentViewForgetsTheAccount() throws {
        let view = try source("iosApp/ContentView.swift")
        let start = try XCTUnwrap(view.range(of: ".onChange(of: authVM.isLoggedIn) { _, loggedIn in"))
        let signedOut = try XCTUnwrap(view.range(of: "if !loggedIn {", range: start.upperBound..<view.endIndex))
        let end = try XCTUnwrap(view.range(of: "selectedTab = .home", range: signedOut.upperBound..<view.endIndex))
        let block = view[signedOut.upperBound..<end.lowerBound]
        XCTAssertTrue(block.contains("storeVM.cancelPendingPurchase()"))
        XCTAssertTrue(block.contains("storeVM.forgetAccount()"),
                      "a sign-out leaves the last account's purchase banners and refusals")
    }

    func testTheServiceKeepsNothingOfItsOwnAndAnnouncesOnlyAPurchase() throws {
        let service = try source("iosApp/Services/StoreKitService.swift")
        XCTAssertTrue(service.contains("private var account = StoreAccountState()"))
        XCTAssertTrue(service.contains("account.signedOut()"))
        for own in ["terminallyRefused", "var refusals", "var lastRefusalText"] {
            XCTAssertFalse(service.contains(own), "\(own) is back in StoreKitService, where a sign-out misses it")
        }
        // The session is read before the request goes out.
        let asked = try XCTUnwrap(service.range(of: "let asked = account.session"))
        let submit = try XCTUnwrap(service.range(of: "await submit(jws:"))
        XCTAssertLessThan(asked.lowerBound, submit.lowerBound)
        let begun = try XCTUnwrap(service.range(of: "let startedIn = account.session"))
        let sweep = try XCTUnwrap(service.range(of: "await sweepCurrentEntitlements()"))
        XCTAssertLessThan(begun.lowerBound, sweep.lowerBound)
        // One announcing caller: the purchase itself.
        XCTAssertEqual(service.components(separatedBy: "announce: true").count - 1, 1)
        XCTAssertTrue(service.contains("_ = await ingest(verification, announce: true)"))
        // The silent ones: the listener, the two sweeps, and the question
        // before the payment sheet, which shows its own answer.
        XCTAssertEqual(service.components(separatedBy: "announce: false").count - 1, 4)
    }

    func testAPurchaseIsSentWhateverWasRefusedBeforeAndAnsweredInTheAppsWords() throws {
        let service = try source("iosApp/Services/StoreKitService.swift")
        let asks = try XCTUnwrap(service.range(
            of: "guard account.mayAsk(transaction.originalID, announce: announce) else {"))
        let sends = try XCTUnwrap(service.range(of: "await submit(jws: verification.jwsRepresentation)"))
        XCTAssertLessThan(asks.lowerBound, sends.lowerBound)
        XCTAssertFalse(service.contains("isRefused("), "a purchase just paid is skipped without a request")
        XCTAssertTrue(service.contains("message: announce ? refusal.messageAfterPayment : message,"))
        XCTAssertTrue(service.contains("account.notSent(.error(announce ? PurchaseAnswer.unverified : text),"))
    }

    func testTheAnswerIsShownByTheAppAndNotByOneScreen() throws {
        let app = try source("iosApp/BirdoVPNApp.swift")
        let alert = try XCTUnwrap(app.range(of: ".modifier(PurchaseAnswerAlert())"))
        // Inside the environment that carries what it reads, or it crashes.
        for object in [".environmentObject(storeVM)", ".environmentObject(authVM)"] {
            let carrier = try XCTUnwrap(app.range(of: object), object)
            XCTAssertLessThan(alert.lowerBound, carrier.lowerBound, object)
        }

        let view = try source("iosApp/Views/Components/PurchaseAnswerAlert.swift")
        XCTAssertTrue(view.contains("get: { mayShow && store.purchaseAnswer != nil }"))
        XCTAssertTrue(view.contains("if !presented { store.purchaseAnswer = nil }"))
        XCTAssertTrue(view.contains("Text(answer.text)"))
        XCTAssertTrue(view.contains("Button(\"Manage subscription\") { SystemOpen.manageSubscriptions() }"))
    }
}
