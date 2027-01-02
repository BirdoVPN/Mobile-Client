import XCTest

/// A purchase that is approved later, or whose answer the app did not live to
/// see, is still answered. `OpenPurchase` keeps the product, in a throwaway
/// suite here, and says what counts as the user's own; `StoreAccountState`
/// keeps the answer. Both run here. `StoreKitService` needs StoreKit and cannot
/// compile into this bundle, so its use of them is pinned from the source.
final class OpenPurchaseTests: XCTestCase {

    private let suite = "OpenPurchaseTests"
    private var defaults: UserDefaults!
    private let monthly = BirdoStoreProduct.operativeMonthly.rawValue
    private let yearly = BirdoStoreProduct.operativeYearly.rawValue

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    // MARK: - How long a purchase is open

    func testAPurchaseIsOpenUntilItIsAnswered() {
        XCTAssertFalse(OpenPurchase.isOpen(monthly, in: defaults), "nothing was bought")
        OpenPurchase.begin(monthly, in: defaults)
        XCTAssertTrue(OpenPurchase.isOpen(monthly, in: defaults))
        XCTAssertFalse(OpenPurchase.isOpen(yearly, in: defaults), "a renewal of something else stays silent")

        OpenPurchase.begin(yearly, in: defaults)
        XCTAssertTrue(OpenPurchase.isOpen(yearly, in: defaults), "the newest counts")
        XCTAssertFalse(OpenPurchase.isOpen(monthly, in: defaults))

        OpenPurchase.end(in: defaults)
        XCTAssertFalse(OpenPurchase.isOpen(yearly, in: defaults))
    }

    /// "Could not confirm it just now" is no decision: the purchase stays open.
    func testOnlyADecisionEndsAnOpenPurchase() {
        for refusal in [StoreLinkRefusal.needsSignIn, .rateLimited, .transient] {
            OpenPurchase.begin(monthly, in: defaults)
            OpenPurchase.refused(refusal, in: defaults)
            XCTAssertTrue(OpenPurchase.isOpen(monthly, in: defaults), "\(refusal): its decision will not be shown")
        }
        for refusal in [StoreLinkRefusal.alreadyLinkedToAnotherAccount, .notThePurchaser, .productUnmapped,
                        .jwsInvalid] {
            OpenPurchase.begin(monthly, in: defaults)
            OpenPurchase.refused(refusal, in: defaults)
            XCTAssertFalse(OpenPurchase.isOpen(monthly, in: defaults), "\(refusal): shown again and again")
        }
    }

    func testThePurchaseItselfAndWhatComesOfAnOpenOneAreTheUsersOwn() {
        XCTAssertFalse(OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults))
        XCTAssertTrue(OpenPurchase.isTheUsersOwn(monthly, announce: true, in: defaults))
        OpenPurchase.begin(monthly, in: defaults)
        XCTAssertTrue(OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults))
        XCTAssertFalse(OpenPurchase.isTheUsersOwn(yearly, announce: false, in: defaults))
    }

    /// The user closes a second payment sheet. The first purchase still waits
    /// for its approval, and what comes of it is still the user's own.
    func testACancelledSheetLeavesWhatWasOpenBefore() {
        let nothing = OpenPurchase.begin(yearly, in: defaults)
        XCTAssertNil(nothing)
        OpenPurchase.cancelled(yearly, before: nothing, in: defaults)
        XCTAssertFalse(OpenPurchase.isOpen(yearly, in: defaults), "nothing was bought")

        for second in [monthly, yearly] {
            OpenPurchase.begin(monthly, in: defaults)
            let first = OpenPurchase.begin(second, in: defaults)
            OpenPurchase.cancelled(second, before: first, in: defaults)
            XCTAssertTrue(OpenPurchase.isOpen(monthly, in: defaults), "\(second): the first purchase is forgotten")
        }

        // A sign-out while the second sheet was open has ended both.
        let waiting = OpenPurchase.begin(yearly, in: defaults)
        XCTAssertEqual(waiting, monthly)
        OpenPurchase.end(in: defaults)
        OpenPurchase.cancelled(yearly, before: waiting, in: defaults)
        XCTAssertFalse(OpenPurchase.isOpen(monthly, in: defaults), "the next account hears about it")
    }

    // MARK: - What the user hears

    /// The approval comes through the listener. The same subscription was
    /// refused at the start of the app, silently; the purchase is sent all the
    /// same, and its refusal speaks of the money.
    func testAnApprovedPurchaseIsSentAndAnswered() {
        let refusal = StoreLinkRefusal.alreadyLinkedToAnotherAccount
        var state = StoreAccountState()
        state.refused(refusal, originalID: 7, message: "Linked elsewhere.", announce: false, asked: state.session)

        let before = OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults)
        XCTAssertFalse(state.mayAsk(7, announce: before), "a renewal is not asked about twice")

        OpenPurchase.begin(monthly, in: defaults)
        let own = OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults)
        XCTAssertTrue(state.mayAsk(7, announce: own))
        state.refused(refusal, originalID: 7, message: refusal.messageAfterPayment, announce: own, asked: state.session)
        XCTAssertEqual(state.purchaseAnswer, .afterPayment(refusal.messageAfterPayment))
    }

    /// The connection was lost right after the payment. The server's decision
    /// comes at the next start of the app, and is shown.
    func testADecisionThatComesAtTheNextStartIsShown() {
        OpenPurchase.begin(monthly, in: defaults)
        OpenPurchase.refused(.transient, in: defaults)

        let refusal = StoreLinkRefusal.alreadyLinkedToAnotherAccount
        var state = StoreAccountState()
        let own = OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults)
        state.refused(refusal, originalID: 7, message: refusal.messageAfterPayment, announce: own, asked: state.session)
        XCTAssertEqual(state.purchaseAnswer, .afterPayment(refusal.messageAfterPayment),
                       "the last word is still that the purchase is safe")

        OpenPurchase.refused(refusal, in: defaults)
        XCTAssertFalse(OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults), "decided, and said once")
    }

    /// The listener and the check after the sign-in have both sent the open
    /// purchase before the first answer came. One answer decides; a lost
    /// connection that is reported after it says nothing.
    func testALateAnswerDoesNotReplaceTheDecision() {
        let decision = StoreLinkRefusal.alreadyLinkedToAnotherAccount
        OpenPurchase.begin(monthly, in: defaults)
        let sentAsOwn = OpenPurchase.isTheUsersOwn(monthly, announce: false, in: defaults)
        var state = StoreAccountState()
        for refusal in [StoreLinkRefusal.rateLimited, decision, .transient] {
            let own = OpenPurchase.isStillTheUsersOwn(monthly, sentAsOwn: sentAsOwn, announce: false, in: defaults)
            if own { OpenPurchase.refused(refusal, in: defaults) }
            state.refused(refusal, originalID: 7, message: refusal.messageAfterPayment,
                          announce: own, asked: state.session)
        }
        XCTAssertEqual(state.purchaseAnswer, .afterPayment(decision.messageAfterPayment))
        XCTAssertEqual(state.notice?.text, decision.messageAfterPayment)

        // The purchase itself is answered in every case.
        XCTAssertTrue(OpenPurchase.isStillTheUsersOwn(monthly, sentAsOwn: true, announce: true, in: defaults))
        // Sent before the user bought anything: the answer is about something else.
        OpenPurchase.begin(monthly, in: defaults)
        XCTAssertFalse(OpenPurchase.isStillTheUsersOwn(monthly, sentAsOwn: false, announce: false, in: defaults))
    }

    /// The question before the next payment sheet also asks about the open
    /// purchase. What it learns about that money is not replaced by "Nothing
    /// was charged".
    func testTheAnswerAboutAPaymentIsNotReplacedByAStop() {
        for refusal in [StoreLinkRefusal.alreadyLinkedToAnotherAccount, .transient] {
            var state = StoreAccountState()
            state.refused(refusal, originalID: 7, message: refusal.messageAfterPayment,
                          announce: true, asked: state.session)
            let check = PurchaseCheck.decide([PurchaseCheck.answer(given: false, refusal: state.refusal(of: 7))])
            XCTAssertFalse(state.mayStart(check, asked: state.session), "\(refusal): the payment sheet opens")
            XCTAssertEqual(state.purchaseAnswer, .afterPayment(refusal.messageAfterPayment), "\(refusal)")
            XCTAssertEqual(state.notice?.text, refusal.messageAfterPayment, "\(refusal): the banner says the same")

            // Read and dismissed. The next tap gets its own answer.
            state.purchaseAnswer = nil
            XCTAssertFalse(state.mayStart(check, asked: state.session))
            XCTAssertEqual(state.purchaseAnswer, .notStarted(check.stopText ?? ""), "\(refusal)")
        }
        XCTAssertTrue(PurchaseAnswer.afterPayment("Paid.").isAboutAPayment)
        XCTAssertFalse(PurchaseAnswer.notStarted("Nothing was charged.").isAboutAPayment)
    }

    /// The alert still waits, because another sheet is open. The next tap clears
    /// the banner and is stopped: the banner says the waiting answer again.
    func testAStoppedTapSaysAgainWhatStillWaits() {
        for refusal in [StoreLinkRefusal.alreadyLinkedToAnotherAccount, .transient] {
            let text = refusal.messageAfterPayment
            var state = StoreAccountState()
            state.refused(refusal, originalID: 7, message: text, announce: true, asked: state.session)
            let shown = state.notice
            XCTAssertFalse(state.mayStart(.otherBirdoAccount, asked: state.session))
            XCTAssertEqual(state.notice, shown, "\(refusal): it is there already")

            state.notice = nil
            XCTAssertFalse(state.mayStart(.otherBirdoAccount, asked: state.session))
            XCTAssertEqual(state.notice?.text, text, "\(refusal): the tap ends without a word")
            XCTAssertEqual(state.purchaseAnswer, .afterPayment(text), "\(refusal)")
        }
    }

    /// The plan came after all: "could not confirm it" goes.
    func testAPlanThatComesAfterAllTakesTheAnswerAway() {
        var state = StoreAccountState()
        state.refused(.transient, originalID: 7, message: "Not confirmed yet.", announce: true, asked: state.session)
        XCTAssertNotNil(state.purchaseAnswer)
        state.linked(duplicate: nil, success: nil, asked: state.session)
        XCTAssertNotNil(state.purchaseAnswer, "another subscription says nothing about this purchase")
        state.linked(duplicate: nil, success: .success("Active."), asked: state.session)
        XCTAssertNil(state.purchaseAnswer)
        XCTAssertEqual(state.notice?.text, "Active.")
    }

    // MARK: - Where it is wired (source pins)

    /// StoreKitService.swift without comments, from `start` up to the line that
    /// closes the function.
    private func function(_ start: String) throws -> String {
        // .../iosApp/BirdoVPNTests/OpenPurchaseTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("iosApp/Services/StoreKitService.swift")
        let service = SwiftSourceScan.code(try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n"))
        let head = try XCTUnwrap(service.range(of: start), "\(start) is gone")
        let end = try XCTUnwrap(service.range(of: "\n    }\n", range: head.upperBound..<service.endIndex))
        return String(service[head.upperBound..<end.lowerBound])
    }

    private func assertInOrder(_ parts: [String], in code: String) throws {
        var from = code.startIndex
        for part in parts {
            let found = try XCTUnwrap(code.range(of: part, range: from..<code.endIndex), "\(part): gone or moved")
            from = found.upperBound
        }
    }

    func testAPurchaseIsOpenFromThePaymentSheetToTheAnswer() throws {
        try assertInOrder(["guard await paymentMayStart() else { return }",
                           "let openBefore = OpenPurchase.begin(product.id)",
                           "product.purchase(",
                           "case .userCancelled:",
                           "OpenPurchase.cancelled(product.id, before: openBefore)",
                           "case .pending:"],
                          in: try function("func purchase(_ product: Product) async {"))
        try assertInOrder(["case .verified(let transaction):",
                           "let announce = OpenPurchase.isTheUsersOwn(transaction.productID, announce: isThePurchase)",
                           "account.mayAsk(transaction.originalID, announce: announce)",
                           "case .accepted(let result):",
                           "if announce { OpenPurchase.end() }",
                           "case .refused(let refusal, let message):",
                           "OpenPurchase.isStillTheUsersOwn(transaction.productID, sentAsOwn: announce,",
                           "announce: isThePurchase)",
                           "if announce { OpenPurchase.refused(refusal) }",
                           "account.refused(refusal, originalID: transaction.originalID,"],
                          in: try function("private func ingest(_ verification: VerificationResult<Transaction>,"))
        XCTAssertTrue(try function("func forgetAccount() {").contains("OpenPurchase.end()"),
                      "the next account hears about the last one's purchase")
    }

    /// The approval can come in a form that StoreKit cannot verify. It is not
    /// sent, so nothing is decided, but the user hears about the money.
    func testAnApprovedPurchaseThatIsNotVerifiedIsAnsweredToo() throws {
        try assertInOrder(["case .unverified(let transaction, let error):",
                           "let announce = OpenPurchase.isTheUsersOwn(transaction.productID, announce: isThePurchase)",
                           "account.notSent(.error(announce ? PurchaseAnswer.unverified : text), announce: announce)",
                           "case .verified(let transaction):"],
                          in: try function("private func ingest(_ verification: VerificationResult<Transaction>,"))
    }
}
