import XCTest

/// MR-3363: nothing is sold before the account's plan is known. The paywall
/// drew Subscribe while `/vpn/stats` was loading and after it had failed, also
/// for an account that pays on the website or in Google Play.
final class PurchaseOfferTests: XCTestCase {

    private func decide(guest: Bool = false, read: Bool = false, reading: Bool = false,
                        elsewhere: Bool = false) -> PurchaseOffer {
        PurchaseOffer.decide(isGuest: guest, planRead: read, isReading: reading, paidElsewhere: elsewhere)
    }

    func testNoButtonBeforeThePlanIsKnown() {
        XCTAssertEqual(decide(reading: true), .checkingPlan)
        XCTAssertEqual(decide(), .planUnreadable, "the read failed, or there was none: the wait must end")
    }

    func testAKnownPlanDecides() {
        XCTAssertEqual(decide(read: true), .offer)
        XCTAssertEqual(decide(read: true, elsewhere: true), .paidElsewhere)
        // A refresh under way does not take the button or the reason away.
        XCTAssertEqual(decide(read: true, reading: true), .offer)
        XCTAssertEqual(decide(read: true, reading: true, elsewhere: true), .paidElsewhere)
    }

    /// App Review 5.1.1(v), 2.1(b): a guest has no plan to read, and the button
    /// takes them through sign-in.
    func testAGuestStillGetsTheSignInButton() {
        XCTAssertEqual(decide(guest: true), .offer)
    }

    func testTheWords() {
        XCTAssertEqual(PurchaseOffer.checkingText, "Checking your plan…")
        XCTAssertEqual(PurchaseOffer.unreadableText,
                       "Birdo could not read your plan, so nothing can be bought here right now.")
    }

    /// The server refuses a purchase token while the account still pays
    /// somewhere else.
    func testAnAccountThatAlreadyPaysIsToldSo() {
        func notice(_ status: Int?, _ code: String?, _ message: String?) -> String? {
            StorePurchaseGate.refusalNotice(status: status, code: code, message: message)
        }
        let elsewhere = "Your plan is already active on this account. If you bought it outside the App Store, "
            + "manage it where you bought it: subscribing here would bill you twice."
        // The server's sentence for this one sends the user to the website.
        XCTAssertEqual(notice(409, "WEB_SUBSCRIPTION_ACTIVE", "To switch, cancel it on birdo.app."), elsewhere)
        // Any other keeps the server's words, a code of tomorrow included.
        for code in ["STORE_SUBSCRIPTION_ACTIVE", "SOMETHING_NEW", nil] {
            XCTAssertEqual(notice(409, code, "You already have one."), "You already have one. Nothing was charged.")
            XCTAssertEqual(notice(409, code, nil), elsewhere)
            XCTAssertEqual(notice(409, code, ""), elsewhere)
        }
        // Not a refusal of that kind: the general sentences stand.
        for status in [nil, 401, 429, 500, 503] {
            XCTAssertNil(notice(status, "WEB_SUBSCRIPTION_ACTIVE", "text"), String(describing: status))
        }
    }

    // MARK: - Source pins (these files cannot be compiled into this bundle)

    /// The code without its comments (SwiftSourceScan), every run of white
    /// space one space.
    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func slice(_ text: String, from start: String, to end: String) throws -> String {
        let first = try XCTUnwrap(text.range(of: start), "no \(start)")
        let last = try XCTUnwrap(text.range(of: end, range: first.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[first.lowerBound..<last.lowerBound])
    }

    func testThePaywallDrawsSubscribeOnlyForAnOffer() throws {
        let view = try source("iosApp/Views/SubscriptionView.swift")
        XCTAssertTrue(view.contains("PurchaseOffer.decide( isGuest: authVM.isGuest, planRead: vpnVM.subscription != nil, "
                                    + "isReading: vpnVM.isLoadingSubscription, paidElsewhere: StorePurchaseGate.paidElsewhere("))
        let control = try slice(view, from: "private func purchaseControl(", to: "private func waitingLine(")
        XCTAssertTrue(control.contains("else if purchaseOffer == .checkingPlan { waitingLine(PurchaseOffer.checkingText) }"), control)
        let gate = try XCTUnwrap(control.range(of: "else if purchaseOffer == .offer, let product {"), control)
        let button = try XCTUnwrap(control.range(of: "store.purchase(product)"), control)
        XCTAssertLessThan(gate.lowerBound, button.lowerBound)
        XCTAssertEqual(view.components(separatedBy: "store.purchase(").count - 1, 1, "a second way to buy")
        // The failure is said, and "Try again" reads the plan.
        XCTAssertTrue(view.contains("if purchaseOffer == .planUnreadable { return PurchaseOffer.unreadableText }"))
        XCTAssertTrue(view.contains("if let unavailableReason { purchasingUnavailableCard(unavailableReason) }"))
        XCTAssertTrue(view.contains("if vpnVM.subscription == nil { vpnVM.refreshSubscription(force: true) }"))
    }

    /// A tap can come long after the plan on screen was read, so the plan is
    /// asked for again, before the server mints a token and Apple's sheet opens.
    func testEveryPaymentSheetIsPrecededByTheQuestion() throws {
        let service = try source("iosApp/Services/StoreKitService.swift")
        let purchase = try slice(service, from: "func purchase(_ product: Product) async {", to: "func restorePurchases()")
        let places = try ["guard await planAllowsPurchase(product.id) else { return }",
                          "try await api.mintApplePurchaseToken()",
                          "product.purchase(options: [.appAccountToken(appAccountToken)])"].map {
            try XCTUnwrap(purchase.range(of: $0), "purchase() has no \($0)").lowerBound
        }
        XCTAssertEqual(places, places.sorted(), "the question comes after the token or the sheet")
        XCTAssertEqual(service.components(separatedBy: ".purchase(options:").count - 1, 1, "a second payment sheet")
        XCTAssertTrue(purchase.contains("StorePurchaseGate.refusalNotice(status: status, code: code, message: message)"), purchase)

        let question = try slice(service, from: "private func planAllowsPurchase(", to: "func cancelPendingPurchase()")
        for part in ["let stats = await fetchPlanNow()", "await refreshOwnership()", "guard isSignedIn() else { return false }",
                     "PendingPurchaseResume.decide(", "planFetched: stats != nil,", "guard decision != .purchase else { return true }"] {
            XCTAssertTrue(question.contains(part), "planAllowsPurchase() has no \(part)")
        }
        let resume = try slice(service, from: "func resumePendingPurchase() async {", to: "private func planAllowsPurchase(")
        XCTAssertTrue(resume.contains("await purchase(product)"), "a resumed purchase goes another way: \(resume)")
    }

    /// Without this wire the question has no answer and nothing can be bought.
    func testTheAppGivesTheServiceThePlan() throws {
        let root = try source("iosApp/ContentView.swift")
        XCTAssertEqual(root.components(separatedBy: "await vpn?.fetchSubscriptionNow() }").count - 1, 1)
        XCTAssertEqual(root.components(separatedBy: "await vpnVM?.fetchSubscriptionNow() }").count - 1, 1)
    }
}
