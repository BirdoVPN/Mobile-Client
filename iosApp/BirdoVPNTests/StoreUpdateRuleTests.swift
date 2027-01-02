import XCTest

/// The transaction listener must not hand the server a transaction that is
/// over. `StoreUpdateRule` (StoreCatalog.swift) decides; `StoreKitService`
/// needs StoreKit and cannot compile into this bundle, so its use of the rule
/// is pinned from the source.
final class StoreUpdateRuleTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func stillCounts(isUpgraded: Bool = false, endsIn seconds: TimeInterval?, revoked: Bool = false) -> Bool {
        StoreUpdateRule.stillCounts(isUpgraded: isUpgraded,
                                    expirationDate: seconds.map { now.addingTimeInterval($0) },
                                    revocationDate: revoked ? now.addingTimeInterval(-60) : nil,
                                    now: now)
    }

    // MARK: - The rule

    func testARunningPurchaseIsSent() {
        XCTAssertTrue(stillCounts(endsIn: 1))
        XCTAssertTrue(stillCounts(endsIn: 30 * 86_400))
        XCTAssertTrue(stillCounts(endsIn: nil), "a purchase without an end has not ended")
    }

    func testAnEndedMonthIsNotSent() {
        XCTAssertFalse(stillCounts(endsIn: 0))
        XCTAssertFalse(stillCounts(endsIn: -1))
        XCTAssertFalse(stillCounts(endsIn: -30 * 86_400))
    }

    /// Its own month would still run: only the flag says that it was replaced.
    func testAPlanThatAnUpgradeReplacedIsNotSent() {
        XCTAssertFalse(stillCounts(isUpgraded: true, endsIn: 30 * 86_400))
        XCTAssertFalse(stillCounts(isUpgraded: true, endsIn: nil))
    }

    func testARefundedPurchaseIsNotSent() {
        XCTAssertFalse(stillCounts(endsIn: 30 * 86_400, revoked: true))
        XCTAssertFalse(stillCounts(endsIn: nil, revoked: true))
    }

    // MARK: - Where it is wired (source pins)

    /// The text of StoreKitService.swift without comments, from `start` up to
    /// the line that closes the function.
    private func function(_ start: String) throws -> String {
        // .../iosApp/BirdoVPNTests/StoreUpdateRuleTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("iosApp/Services/StoreKitService.swift")
        let service = SwiftSourceScan.code(try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n"))
        let head = try XCTUnwrap(service.range(of: start), "\(start) is gone")
        let end = try XCTUnwrap(service.range(of: "\n    }\n", range: head.upperBound..<service.endIndex))
        return String(service[head.upperBound..<end.lowerBound])
    }

    func testTheListenerAsksTheRuleBeforeAnythingIsSent() throws {
        let start = try function("func start() {")
        XCTAssertTrue(start.contains("for await update in Transaction.updates {"))
        XCTAssertTrue(start.contains("await self.receive(update)"))
        XCTAssertFalse(start.contains("ingest("), "the listener sends without asking the rule")

        let receive = try function("private func receive(_ update: VerificationResult<Transaction>) async {")
        for field in ["isUpgraded", "expirationDate", "revocationDate"] {
            XCTAssertTrue(receive.contains("\(field): transaction.\(field)"), field)
        }
        XCTAssertTrue(receive.contains("if case .verified(let transaction) = update,"),
                      "only a purchase that StoreKit has verified may be finished here")
        XCTAssertTrue(receive.contains("now: Date())"), "an ended month counts as running")
        let over = try XCTUnwrap(receive.range(of: "!StoreUpdateRule.stillCounts("))
        let finished = try XCTUnwrap(receive.range(of: "await transaction.finish()", range: over.upperBound..<receive.endIndex))
        let refund = try XCTUnwrap(receive.range(of: "if transaction.revocationDate != nil { onEntitlementChanged() }",
                                                 range: finished.upperBound..<receive.endIndex),
                                   "a refund no longer reaches the screen")
        let done = try XCTUnwrap(receive.range(of: "return", range: refund.upperBound..<receive.endIndex))
        XCTAssertNotNil(receive.range(of: "await ingest(update, announce: false)", range: done.upperBound..<receive.endIndex))
        XCTAssertEqual(receive.components(separatedBy: "ingest(").count - 1, 1)
    }

    /// What the rule leaves out is safe only because these two send everything
    /// StoreKit still counts.
    func testTheSweepsStillSendEveryCurrentEntitlement() throws {
        for sweep in ["func linkExistingEntitlementsAfterSignIn() async {",
                      "private func sweepCurrentEntitlements() async -> StoreRestoreOutcome {"] {
            let body = try function(sweep)
            XCTAssertTrue(body.contains("for await entitlement in Transaction.currentEntitlements {"), sweep)
            XCTAssertTrue(body.contains("await ingest(entitlement, announce: false)"), sweep)
            XCTAssertFalse(body.contains("StoreUpdateRule"), sweep)
        }
    }
}
