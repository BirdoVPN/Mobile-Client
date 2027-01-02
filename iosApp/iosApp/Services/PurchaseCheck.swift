import Foundation

/// The last question before the App Store's payment sheet: does this Apple
/// Account already have a running Birdo subscription, and does the server give
/// it to the Birdo account that is signed in?
///
/// An Apple Account can have one subscription of a group at a time
/// (developer.apple.com/app-store/subscriptions), and all Birdo products are in
/// one group (BirdoVPN.storekit). So a purchase on top of a running
/// subscription changes that subscription, and the plan can go to the
/// Birdo account the server keeps it with. The sheet opens only when that is
/// the account on screen.
///
/// StoreKit does not know Birdo accounts, so the server is asked, with the
/// request the app also sends after a sign-in and for Restore Purchases
/// (`/link`).
///
/// The account's plan can also come from the App Store while this Apple Account
/// has nothing: bought with another Apple Account. A purchase would then be a
/// second subscription beside it.
///
/// A subscription that has ended is not asked about. What is bought after the
/// end is a new purchase, and the server decides about it when it gets it.
///
/// Foundation-only, so PurchaseCheckTests runs it without StoreKit.
enum PurchaseCheck: Equatable, Sendable {
    /// Open the payment sheet.
    case open
    /// The running subscription belongs to a different Birdo account.
    case otherBirdoAccount
    /// There is a running subscription, and the server did not say whose it is.
    case unanswered
    /// The plan comes from the App Store, and not from this Apple Account.
    case otherAppleAccount

    /// Whether an entry of `Transaction.currentEntitlements` is asked about:
    /// a Birdo subscription that this Apple Account bought itself. One that a
    /// family member shares does not stop its receiver from buying one.
    static func counts(productID: String, boughtHere: Bool) -> Bool {
        boughtHere && BirdoStoreProduct.from(identifier: productID) != nil
    }

    /// The server's answer about one subscription: nil when it gave it to this
    /// account. One that was not sent, because StoreKit could not verify it,
    /// has no answer, and no answer is not a yes.
    static func answer(given: Bool, refusal: StoreLinkRefusal?) -> StoreLinkRefusal? {
        given ? nil : (refusal ?? StoreLinkRefusal.transient)
    }

    /// Whether the account's paid plan comes from an App Store subscription
    /// that runs now, by what the server reports (`/vpn/stats`). A server that
    /// names no source is no reason to stop.
    static func isFromAppStore(plan: String, source: String?, liveSources: [String]?) -> Bool {
        let slug = plan.trimmingCharacters(in: .whitespaces).uppercased()
        guard !slug.isEmpty, slug != "RECON" else { return false }
        let live = (liveSources ?? [])
            .map { $0.uppercased() }
            .filter { !$0.isEmpty && $0 != StorePurchaseGate.sourceFreeFloor }
        if !live.isEmpty { return live.contains(StorePurchaseGate.sourceAppStore) }
        return source?.uppercased() == StorePurchaseGate.sourceAppStore
    }

    /// What runs for this Apple Account answers for itself. The rest is looked
    /// at only when nothing counts.
    ///
    /// - Parameters:
    ///   - answers: `answer`, one for each subscription that counts.
    ///   - planIsFromAppStore: `isFromAppStore`.
    static func decide(_ answers: [StoreLinkRefusal?], planIsFromAppStore: Bool = false) -> PurchaseCheck {
        if answers.isEmpty {
            return planIsFromAppStore ? .otherAppleAccount : .open
        }
        let refusals = answers.compactMap { $0 }
        if refusals.contains(.alreadyLinkedToAnotherAccount) { return .otherBirdoAccount }
        return refusals.isEmpty ? .open : .unanswered
    }

    /// Why the sheet stays closed; nil when it opens.
    var stopText: String? {
        switch self {
        case .open:
            return nil
        case .otherBirdoAccount:
            return "This Apple Account already has a Birdo subscription, and it belongs to a different "
                + "Birdo account. A purchase here may not give this account a plan, so it was not "
                + "started. Nothing was charged. Sign in to that account to use the plan. If you cannot, "
                + "you can cancel the subscription with Manage subscription. If you need help, contact "
                + "support."
        case .unanswered:
            return "This Apple Account already has a Birdo subscription, and Birdo could not check which "
                + "Birdo account it belongs to. So the purchase was not started. Nothing was charged. Try "
                + "again in a minute. If it stays like this, contact support."
        case .otherAppleAccount:
            return "This account's plan comes from the App Store, but the Apple Account on this device has "
                + "no running Birdo subscription. A purchase here could be a second subscription, so it was "
                + "not started. Nothing was charged. To change the plan, use the Apple Account that bought "
                + "it. If you already do, tap Restore Purchases and try again. If it stays like this, "
                + "contact support."
        }
    }
}

/// When the answer to a tap on Subscribe may appear (`PurchaseAnswerAlert`).
///
/// The sign-in sheet and the alert hang on the same screen, and an alert that
/// is asked for while a sheet is closing may never be shown. A guest who signs
/// in to buy can be answered in just that moment. So the answer waits until
/// the sheet has been gone for a while.
struct AnswerMoment: Equatable, Sendable {
    /// Seconds. Meant to be longer than a sheet takes to close.
    static let pause: TimeInterval = 1

    private enum SignInSheet: Equatable, Sendable {
        case away, open, closing
    }

    private var sheet = SignInSheet.away

    init() {}

    var isClosing: Bool { sheet == .closing }

    /// - Parameter sheetIsOpen: the sheet's own switch, which is ahead of
    ///   `sheetChanged` by a moment when it goes on.
    func mayShow(sheetIsOpen: Bool) -> Bool {
        !sheetIsOpen && sheet == .away
    }

    mutating func sheetChanged(isOpen: Bool) {
        if isOpen {
            sheet = .open
        } else if sheet == .open {
            sheet = .closing
        }
    }

    /// `pause` has passed since the sheet began to close.
    mutating func pauseIsOver() {
        if sheet == .closing { sheet = .away }
    }
}
