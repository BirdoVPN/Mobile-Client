import XCTest

/// Whether the App Store's payment sheet may open. `PurchaseCheck` decides,
/// `StoreAccountState` keeps the server's answers and gives the word, and
/// `AnswerMoment` says when the alert may appear; all three run here.
/// `StoreKitService` needs StoreKit and cannot compile into this bundle, so its
/// use of them is pinned from the source, and the alert's too.
final class PurchaseCheckTests: XCTestCase {

    private static let otherRefusals: [StoreLinkRefusal] = [
        .notThePurchaser, .productUnmapped, .jwsInvalid, .needsSignIn, .rateLimited, .transient,
    ]

    /// Every answer of the check that keeps the sheet closed.
    private static let stops: [PurchaseCheck] = [.otherBirdoAccount, .unanswered, .otherAppleAccount]

    // MARK: - The rule

    func testAnAppleAccountWithoutASubscriptionMayBuy() {
        XCTAssertEqual(PurchaseCheck.decide([]), .open)
        XCTAssertNil(PurchaseCheck.open.stopText)
    }

    /// The server gave the running subscription to this account: a change of
    /// plan.
    func testTheAccountsOwnSubscriptionMayBeChanged() {
        XCTAssertEqual(PurchaseCheck.decide([nil]), .open)
        XCTAssertEqual(PurchaseCheck.decide([nil, nil]), .open)
    }

    func testASubscriptionOfAnotherBirdoAccountKeepsTheSheetClosed() {
        XCTAssertEqual(PurchaseCheck.decide([.alreadyLinkedToAnotherAccount]), .otherBirdoAccount)
        XCTAssertEqual(PurchaseCheck.decide([nil, .alreadyLinkedToAnotherAccount]), .otherBirdoAccount)
        XCTAssertEqual(PurchaseCheck.decide([.transient, .alreadyLinkedToAnotherAccount]), .otherBirdoAccount,
                       "what the server did say counts more than what it did not")
    }

    /// Something runs, and nobody knows whose it is: no payment on a guess.
    func testNoSheetWithoutAnAnswer() {
        for refusal in Self.otherRefusals {
            XCTAssertEqual(PurchaseCheck.decide([refusal]), .unanswered, "\(refusal)")
            XCTAssertEqual(PurchaseCheck.decide([nil, refusal]), .unanswered, "\(refusal)")
        }
    }

    /// A subscription that was not sent, because StoreKit could not verify it,
    /// has no refusal either. It is still not a yes.
    func testOnlyTheServersYesCounts() {
        XCTAssertNil(PurchaseCheck.answer(given: true, refusal: nil))
        XCTAssertNil(PurchaseCheck.answer(given: true, refusal: .transient), "refused before, given now")
        for refusal in Self.otherRefusals + [.alreadyLinkedToAnotherAccount] {
            XCTAssertEqual(PurchaseCheck.answer(given: false, refusal: refusal), refusal)
        }
        let notSent = PurchaseCheck.answer(given: false, refusal: nil)
        XCTAssertEqual(PurchaseCheck.decide([notSent]), .unanswered, "a payment on a guess")
    }

    func testOnlyBirdoSubscriptionsBoughtByThisAppleAccountAreAskedAbout() {
        for product in BirdoStoreProduct.allCases {
            XCTAssertTrue(PurchaseCheck.counts(productID: product.rawValue, boughtHere: true))
            XCTAssertFalse(PurchaseCheck.counts(productID: product.rawValue, boughtHere: false),
                           "the receiver of a shared subscription may buy one")
        }
        XCTAssertFalse(PurchaseCheck.counts(productID: "app.birdo.vpn.other", boughtHere: true))
    }

    // MARK: - A plan that another Apple Account pays for

    func testAPlanOfAnotherAppleAccountIsNotBoughtTwice() {
        XCTAssertEqual(PurchaseCheck.decide([], planIsFromAppStore: true), .otherAppleAccount)
        // This Apple Account's own subscription answers for itself.
        XCTAssertEqual(PurchaseCheck.decide([nil], planIsFromAppStore: true), .open)
        XCTAssertEqual(PurchaseCheck.decide([.transient], planIsFromAppStore: true), .unanswered)
        let text = PurchaseCheck.otherAppleAccount.stopText ?? ""
        XCTAssertTrue(text.contains("use the Apple Account that bought it"), text)
        XCTAssertTrue(text.contains("tap Restore Purchases"), text)
    }

    func testWhichPlansComeFromTheAppStore() {
        func fromAppStore(_ plan: String, _ source: String?, _ live: [String]?) -> Bool {
            PurchaseCheck.isFromAppStore(plan: plan, source: source, liveSources: live)
        }
        XCTAssertTrue(fromAppStore("OPERATIVE", "APPLE_APP_STORE", nil))
        XCTAssertTrue(fromAppStore("operative", nil, ["apple_app_store"]))
        XCTAssertTrue(fromAppStore("SOVEREIGN", "WEB", ["WEB", "APPLE_APP_STORE"]))
        XCTAssertTrue(fromAppStore("OPERATIVE", "APPLE_APP_STORE", ["FREE_FLOOR"]), "the free floor names no store")
        // What runs now counts, not the source that is named beside it.
        XCTAssertFalse(fromAppStore("OPERATIVE", "APPLE_APP_STORE", ["WEB"]))
        XCTAssertFalse(fromAppStore("OPERATIVE", "GOOGLE_PLAY", nil))
        XCTAssertFalse(fromAppStore("OPERATIVE", nil, nil), "nothing reported is no reason to stop")
        XCTAssertFalse(fromAppStore("RECON", "APPLE_APP_STORE", nil), "a free account may buy")
        XCTAssertFalse(fromAppStore(" ", "APPLE_APP_STORE", nil))
    }

    /// The plan is fetched afresh, and only when this Apple Account has nothing.
    func testThePlanIsFetchedWhenThisAppleAccountHasNothing() throws {
        try assertInOrder(["if answers.isEmpty, let stats = await fetchPlanNow() {",
                           "PurchaseCheck.isFromAppStore(plan: stats.plan, source: stats.source,",
                           "liveSources: stats.liveSources)",
                           "guard !Task.isCancelled, isSignedIn() else { return false }",
                           "planIsFromAppStore: planIsFromAppStore)"],
                          in: try function("private func paymentMayStart() async -> Bool {"))
    }

    // MARK: - The words

    func testEveryStopSaysThatNothingWasChargedAndWhatToDo() {
        for check in Self.stops {
            let text = check.stopText ?? ""
            XCTAssertTrue(text.contains("Nothing was charged."), text)
            XCTAssertTrue(text.contains("not started"), text)
            XCTAssertTrue(text.contains("contact support"), text)
        }
        let other = PurchaseCheck.otherBirdoAccount.stopText ?? ""
        XCTAssertTrue(other.contains("belongs to a different Birdo account"), other)
        XCTAssertTrue(other.contains("Sign in to that account"), other)
        XCTAssertTrue(other.contains("cancel the subscription with Manage subscription"), other)
        XCTAssertFalse(other.contains("transfer"), "nothing is promised: \(other)")
        XCTAssertTrue((PurchaseCheck.unanswered.stopText ?? "").contains("Try again"))
    }

    // MARK: - The rule on the state the service keeps

    /// The check after the sign-in is refused silently. At the tap the server is
    /// asked again, and its answer keeps the sheet closed.
    func testATapAfterASilentRefusalIsStoppedAndAnswered() {
        var state = StoreAccountState()
        state.refused(.alreadyLinkedToAnotherAccount, originalID: 7, message: "Linked elsewhere.",
                      announce: false, asked: state.session)
        XCTAssertNil(state.notice)

        state.forgetRefusals()
        XCTAssertTrue(state.mayAsk(7, announce: false), "the tap asks afresh")
        state.refused(.alreadyLinkedToAnotherAccount, originalID: 7, message: "Linked elsewhere.",
                      announce: false, asked: state.session)

        let check = PurchaseCheck.decide([PurchaseCheck.answer(given: false, refusal: state.refusal(of: 7))])
        XCTAssertEqual(check, .otherBirdoAccount)
        XCTAssertFalse(state.mayStart(check, asked: state.session), "the payment sheet opens")
        XCTAssertEqual(state.purchaseAnswer, .notStarted(check.stopText ?? ""))
    }

    /// The word that opens the sheet or keeps it closed, and the answer that
    /// goes with it.
    func testTheSheetOpensWhenNothingIsInTheWayAndOnlyThen() {
        var free = StoreAccountState()
        XCTAssertTrue(free.mayStart(.open, asked: free.session), "nobody can buy")
        XCTAssertNil(free.purchaseAnswer)
        XCTAssertNil(free.notice)

        for check in Self.stops {
            var state = StoreAccountState()
            XCTAssertFalse(state.mayStart(check, asked: state.session), "\(check): the payment sheet opens")
            let text = check.stopText ?? ""
            XCTAssertFalse(text.isEmpty, "\(check): closed without a word")
            XCTAssertEqual(state.purchaseAnswer, .notStarted(text), "\(check)")
            XCTAssertEqual(state.notice?.text, text, "\(check)")
            XCTAssertEqual(state.notice?.kind, .info, "\(check)")
        }
    }

    func testTheServersLastAnswerIsKeptForEachSubscription() {
        var state = StoreAccountState()
        XCTAssertNil(state.refusal(of: 7))
        state.refused(.transient, originalID: 7, message: "", announce: false, asked: state.session)
        state.refused(.alreadyLinkedToAnotherAccount, originalID: 8, message: "", announce: false,
                      asked: state.session)
        XCTAssertEqual(state.refusal(of: 7), .transient)
        XCTAssertEqual(state.refusal(of: 8), .alreadyLinkedToAnotherAccount)
        XCTAssertFalse(state.isRefused(7), "asked again")
        XCTAssertTrue(state.isRefused(8))
        state.signedOut()
        XCTAssertNil(state.refusal(of: 7))
        XCTAssertNil(state.refusal(of: 8))
    }

    /// The account that tapped has left: the next one is told nothing about it.
    func testAStopForAnAccountThatHasLeftIsNotShown() {
        var state = StoreAccountState()
        let asked = state.session
        state.signedOut()
        XCTAssertFalse(state.mayStart(.otherBirdoAccount, asked: asked))
        XCTAssertFalse(state.mayStart(.open, asked: asked), "the next account has not tapped anything")
        XCTAssertNil(state.purchaseAnswer)
        XCTAssertNil(state.notice)
    }

    // MARK: - When the answer appears

    func testTheAnswerWaitsUntilTheSignInSheetHasGone() {
        var moment = AnswerMoment()
        XCTAssertTrue(moment.mayShow(sheetIsOpen: false), "without a sheet there is nothing to wait for")
        XCTAssertFalse(moment.mayShow(sheetIsOpen: true))

        moment.sheetChanged(isOpen: true)
        XCTAssertFalse(moment.isClosing)
        XCTAssertFalse(moment.mayShow(sheetIsOpen: false), "the sheet has just begun to close")

        moment.sheetChanged(isOpen: false)
        XCTAssertTrue(moment.isClosing)
        XCTAssertFalse(moment.mayShow(sheetIsOpen: false), "the sheet is closing")

        moment.pauseIsOver()
        XCTAssertFalse(moment.isClosing)
        XCTAssertTrue(moment.mayShow(sheetIsOpen: false), "the answer never comes")
        XCTAssertGreaterThanOrEqual(AnswerMoment.pause, 1)
    }

    func testASheetThatComesBackKeepsTheAnswerWaiting() {
        var moment = AnswerMoment()
        moment.sheetChanged(isOpen: false)
        XCTAssertFalse(moment.isClosing, "there was no sheet")

        moment.sheetChanged(isOpen: true)
        moment.sheetChanged(isOpen: false)
        // The window was closed in the pause and is open again.
        moment.sheetChanged(isOpen: false)
        XCTAssertTrue(moment.isClosing)

        moment.sheetChanged(isOpen: true)
        moment.pauseIsOver()
        XCTAssertFalse(moment.mayShow(sheetIsOpen: false), "the end of the first pause does not count")
    }

    // MARK: - Where it is wired (source pins)

    private func assertInOrder(_ parts: [String], in code: String) throws {
        var from = code.startIndex
        for part in parts {
            let found = try XCTUnwrap(code.range(of: part, range: from..<code.endIndex), "\(part): gone or moved")
            from = found.upperBound
        }
    }

    /// The text of StoreKitService.swift without comments, from `start` up to
    /// the line that closes the function.
    private func function(_ start: String) throws -> String {
        let service = try source("Services/StoreKitService.swift")
        let head = try XCTUnwrap(service.range(of: start), "\(start) is gone")
        let end = try XCTUnwrap(service.range(of: "\n    }\n", range: head.upperBound..<service.endIndex))
        return String(service[head.upperBound..<end.lowerBound])
    }

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/PurchaseCheckTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("iosApp/\(path)")
        return SwiftSourceScan.code(try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n"))
    }

    func testNoPaymentSheetOpensWithoutTheCheck() throws {
        XCTAssertEqual(try source("Services/StoreKitService.swift").components(separatedBy: "product.purchase(").count - 1,
                       1, "a second way to the payment sheet")
        let purchase = try function("func purchase(_ product: Product) async {")
        let check = try XCTUnwrap(purchase.range(of: "guard await paymentMayStart() else { return }"))
        XCTAssertNotNil(purchase.range(of: "product.purchase(", range: check.upperBound..<purchase.endIndex))
        XCTAssertNil(purchase.range(of: "product.purchase(", range: purchase.startIndex..<check.lowerBound))
    }

    /// A guest who signs in to buy what this Apple Account already has gets no
    /// sheet, and hears it when that subscription is another account's.
    func testAPurchaseHeldForASignInIsAskedAboutToo() throws {
        let resume = try function("func resumePendingPurchase() async {")
        let owned = try XCTUnwrap(resume.range(of: "alreadyOwned = true"))
        let check = try XCTUnwrap(resume.range(of: "await paymentMayStart()", range: owned.upperBound..<resume.endIndex))
        XCTAssertNotNil(resume.range(of: "await purchase(product)", range: check.upperBound..<resume.endIndex))
    }

    /// The service asks and hands on; the types above decide. So it has two ends
    /// only: a purchase that is over, and the word of `mayStart`.
    func testTheCheckAsksTheServerAboutEverySubscriptionThatCounts() throws {
        let check = try function("private func paymentMayStart() async -> Bool {")
        try assertInOrder(["let asked = account.session",
                           "account.forgetRefusals()",
                           "for await entitlement in Transaction.currentEntitlements {",
                           "PurchaseCheck.counts(productID: transaction.productID,",
                           "boughtHere: transaction.ownershipType == .purchased)",
                           "let given = await ingest(entitlement, announce: false)",
                           "answers.append(PurchaseCheck.answer(given: given,",
                           "refusal: account.refusal(of: transaction.originalID)))",
                           "guard !Task.isCancelled, isSignedIn() else { return false }",
                           "let check = PurchaseCheck.decide(answers",
                           "return account.mayStart(check, asked: asked)"], in: check)
        XCTAssertEqual(check.components(separatedBy: "return ").count - 1, 2, check)
    }

    func testTheAlertAsksWhenItMayAppear() throws {
        try assertInOrder(["let mayShow = moment.mayShow(sheetIsOpen: authVM.isPresentingSignIn)",
                           "get: { mayShow && store.purchaseAnswer != nil }",
                           ".task(id: authVM.isPresentingSignIn) {",
                           "moment.sheetChanged(isOpen: authVM.isPresentingSignIn)",
                           "guard moment.isClosing else { return }",
                           "Task.sleep(for: .seconds(AnswerMoment.pause))",
                           "guard !Task.isCancelled else { return }",
                           "moment.pauseIsOver()"], in: try source("Views/Components/PurchaseAnswerAlert.swift"))
    }
}
