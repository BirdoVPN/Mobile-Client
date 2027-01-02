import XCTest

/// What Restore Purchases asks, in which order (`StoreRestoreSteps`), and what
/// it says (`StoreRestoreOutcome`). Both run here. `StoreKitService` needs
/// StoreKit and cannot compile into this bundle, so what it hands to the steps
/// is pinned from the source.
@MainActor
final class RestoreOutcomeTests: XCTestCase {
    /// StoreKit and the server, as far as Restore is concerned: what this
    /// device knows, and what it knows once the App Store has been asked.
    @MainActor
    private final class Phone {
        var found = StoreRestoreOutcome.nothingToRestore
        var foundAfterSync = StoreRestoreOutcome.nothingToRestore
        var fails = false
        var failsAfterSync = false
        var cancelsThePassword = false
        private(set) var passwordQuestions = 0
        private var isFresh = false

        func restore() async -> StoreRestoreOutcome {
            await StoreRestoreSteps.run(
                look: { self.isFresh ? self.foundAfterSync : self.found },
                paymentIsFailing: { self.isFresh ? self.failsAfterSync : self.fails },
                sync: {
                    self.passwordQuestions += 1
                    if self.cancelsThePassword { throw CancellationError() }
                    self.isFresh = true
                })
        }
    }

    // MARK: - The steps

    func testWhatIsFoundAtOnceNeedsNoPassword() async {
        let answers: [StoreRestoreOutcome] = [.restored(1), .refused("Linked elsewhere."), .failed("Offline.")]
        for answer in answers {
            let phone = Phone()
            phone.found = answer
            phone.fails = true
            let outcome = await phone.restore()
            XCTAssertEqual(outcome, answer)
            XCTAssertEqual(phone.passwordQuestions, 0)
        }
    }

    func testThePasswordIsAskedOnceWhenNothingIsFound() async {
        let phone = Phone()
        let outcome = await phone.restore()
        XCTAssertEqual(outcome, .nothingToRestore)
        XCTAssertEqual(phone.passwordQuestions, 1)
    }

    /// The user has mended the payment method and Apple has taken the payment;
    /// this device still knows the old state. The App Store is asked, and the
    /// subscription is restored.
    func testAPaymentThatWentThroughSinceIsRestored() async {
        let phone = Phone()
        phone.fails = true
        phone.foundAfterSync = .restored(1)
        let outcome = await phone.restore()
        XCTAssertEqual(outcome, .restored(1), "Restore answers from what this device knew before")
        XCTAssertEqual(phone.passwordQuestions, 1)
    }

    /// On a fresh install the state may be known only after the sync.
    func testTheFreshStateDecidesWhetherThePaymentFailed() async {
        for known in [true, false] {
            let phone = Phone()
            phone.fails = known
            phone.failsAfterSync = true
            let failed = await phone.restore()
            XCTAssertEqual(failed, .paymentFailed, "known before: \(known)")

            let other = Phone()
            other.fails = known
            let over = await other.restore()
            XCTAssertEqual(over, .nothingToRestore, "known before: \(known)")
        }
    }

    func testACancelledPasswordQuestionLeavesWhatThisDeviceKnew() async {
        let phone = Phone()
        phone.cancelsThePassword = true
        let nothing = await phone.restore()
        XCTAssertEqual(nothing, .nothingToRestore)
        phone.fails = true
        let failed = await phone.restore()
        XCTAssertEqual(failed, .paymentFailed)
        XCTAssertEqual(phone.passwordQuestions, 2)
    }

    // MARK: - What counts as a failed renewal

    func testOnlyAFailedRenewalOfThisAppleAccountCounts() {
        XCTAssertTrue(FailedRenewal.counts(inBillingRetry: true, boughtHere: true))
        XCTAssertFalse(FailedRenewal.counts(inBillingRetry: true, boughtHere: false),
                       "a shared subscription is paid by the one who shares it")
        XCTAssertFalse(FailedRenewal.counts(inBillingRetry: false, boughtHere: true), "it runs, or it is over")
        XCTAssertFalse(FailedRenewal.counts(inBillingRetry: false, boughtHere: false))
    }

    // MARK: - The words

    /// A failed renewal has its own sentence: the subscription is there, and
    /// the payment is what the user can mend.
    func testAFailedRenewalPaymentIsNotCalledNothing() {
        let outcome = StoreRestoreOutcome.paymentFailed
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertNotEqual(outcome.message, StoreRestoreOutcome.nothingToRestore.message)
        for part in ["Apple could not take the renewal payment", "Check the payment method",
                     "tap Restore Purchases again", "the Birdo account it belongs to"] {
            XCTAssertTrue(outcome.message.contains(part), "\(part) is not in: \(outcome.message)")
        }
    }

    // MARK: - Where it is wired (source pins)

    func testRestoreGoesThroughTheStepsAndReadsTheState() throws {
        // .../iosApp/BirdoVPNTests/RestoreOutcomeTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("iosApp/Services/StoreKitService.swift")
        let service = SwiftSourceScan.code(try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n"))
        var from = service.startIndex
        for part in ["func restorePurchases() async -> StoreRestoreOutcome {",
                     "let outcome = await StoreRestoreSteps.run(",
                     "look: { await sweepCurrentEntitlements() },",
                     "paymentIsFailing: { await renewalPaymentIsFailing() },",
                     "sync: { try await AppStore.sync() })",
                     "account.restored(outcome.isSuccess ?",
                     "private func renewalPaymentIsFailing() async -> Bool {",
                     "if products.isEmpty { await loadProducts() }",
                     "FailedRenewal.counts(inBillingRetry: status.state == .inBillingRetryPeriod,",
                     "boughtHere: transaction.ownershipType == .purchased)"] {
            let found = try XCTUnwrap(service.range(of: part, range: from..<service.endIndex),
                                      "\(part): gone or moved")
            from = found.upperBound
        }
        XCTAssertEqual(service.components(separatedBy: "AppStore.sync()").count - 1, 1, "a second password question")
    }
}
