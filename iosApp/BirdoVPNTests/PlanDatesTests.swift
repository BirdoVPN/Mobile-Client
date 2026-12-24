import XCTest

/// MR-3031: the plan card's date line, from `/auth/me`'s billing dates
/// (birdo-web #1185, MR-2396) and `/vpn/stats`.
///
/// The bodies are the ones the backend's own tests pin (auth.controller.spec.ts,
/// "billing dates"), with the same dates: access ends on 10 February 2030, and 10 days
/// of credit put the next charge on 31 January.
final class PlanDatesTests: XCTestCase {

    private let end = "2030-02-10T12:00:00.000Z"
    private let charge = "2030-01-31T12:00:00.000Z"
    /// 15 January 2030, noon UTC.
    private let now = Date(timeIntervalSince1970: 1_894_708_800)

    private func profile(_ keys: String) throws -> UserProfile {
        let body = #"{"id":"user-1","hasPassword":true,"expiresAt":"\#(end)""# + keys + "}"
        return try JSONDecoder().decode(UserProfile.self, from: Data(body.utf8))
    }

    private func line(_ keys: String, plan: String = "OPERATIVE", status: String? = "ACTIVE",
                      source: String? = "WEB", endsAt: String? = "2030-02-10T12:00:00.000Z",
                      now: Date? = nil) throws -> String {
        PlanDateLine.text(plan: plan, status: status, source: source, endsAt: endsAt,
                          web: try profile(keys).billing, now: now ?? self.now)
    }

    private var withCredit: String {
        #","nextBillingDate":"\#(charge)","cancelAtPeriodEnd":false,"creditDays":10,"accessUntil":"\#(end)""#
    }
    private var noCredit: String {
        #","nextBillingDate":"\#(end)","cancelAtPeriodEnd":false,"creditDays":null,"accessUntil":null"#
    }
    private var setToEnd: String {
        #","nextBillingDate":"\#(end)","cancelAtPeriodEnd":true,"creditDays":null,"accessUntil":null"#
    }
    private let none = #","nextBillingDate":null,"cancelAtPeriodEnd":false,"creditDays":null,"accessUntil":null"#

    // MARK: - The answer of /auth/me

    func testTheFourFieldsAreRead() throws {
        XCTAssertEqual(try profile(withCredit).billing,
                       BillingDates(nextBillingDate: charge, cancelAtPeriodEnd: false,
                                    creditDays: 10, accessUntil: end))
        XCTAssertEqual(try profile(none).billing,
                       BillingDates(nextBillingDate: nil, cancelAtPeriodEnd: false,
                                    creditDays: nil, accessUntil: nil))
    }

    /// An older backend, or a shape this build does not know, costs the dates and
    /// never the profile.
    func testAnOlderOrUnknownAnswerKeepsTheProfile() throws {
        for keys in ["", #","cancelAtPeriodEnd":"no""#,
                     #","cancelAtPeriodEnd":false,"creditDays":"ten""#,
                     #","cancelAtPeriodEnd":false,"nextBillingDate":{}"#] {
            let user = try profile(keys)
            XCTAssertEqual(user.id, "user-1", keys)
            XCTAssertNil(user.billing, keys)
            XCTAssertEqual(try line(keys), "Renews Feb 10, 2030", keys)
        }
    }

    // MARK: - A plan sold on the website

    func testACardSubscriptionWithCreditNamesTheChargeDateAndTheCredit() throws {
        XCTAssertEqual(try line(withCredit), "Renews Jan 31, 2030, then 10 days of credit")
        XCTAssertEqual(try line(withCredit.replacingOccurrences(of: ":10,", with: ":1,")),
                       "Renews Jan 31, 2030, then 1 day of credit")
        XCTAssertEqual(try line(withCredit, status: "TRIALING"), "Renews Jan 31, 2030, then 10 days of credit")
    }

    func testWithoutCreditItNamesTheChargeDateOnly() throws {
        XCTAssertEqual(try line(noCredit), "Renews Feb 10, 2030")
        XCTAssertEqual(try line(withCredit.replacingOccurrences(of: ":10,", with: ":0,")), "Renews Jan 31, 2030")
    }

    /// The row stays ACTIVE until its end, and `/vpn/stats` does not say that it was
    /// cancelled: the card said "Renews" for it.
    func testOneSetToEndSaysWhenAccessEnds() throws {
        XCTAssertEqual(try line(setToEnd), "Access until Feb 10, 2030")
        XCTAssertEqual(try line(setToEnd, status: "CANCELED"), "Access until Feb 10, 2030")
    }

    /// The website's third word. `/vpn/stats` sends the free plan for such a row today, so
    /// the card shows that instead (the second line); if it ever names the plan, the words match.
    func testOneThatIsPastDueExpires() throws {
        XCTAssertEqual(try line(withCredit, status: "PAST_DUE"), "Expires Jan 31, 2030")
        XCTAssertEqual(try line(withCredit, plan: "RECON", source: "FREE_FLOOR", endsAt: nil),
                       "Free tier — upgrade for premium")
    }

    /// MR-2260: never a day that has gone. With credit, access goes on after the charge date.
    func testADayThatHasGoneIsNeverShown() throws {
        let afterCharge = Date(timeIntervalSince1970: 1_896_436_800) // 4 February 2030, noon UTC
        let afterEnd = Date(timeIntervalSince1970: 1_897_214_400) // 13 February 2030, noon UTC
        XCTAssertEqual(try line(withCredit, now: afterCharge), "Access until Feb 10, 2030")
        XCTAssertEqual(try line(withCredit, now: afterEnd), "Active subscription")
        XCTAssertEqual(try line(setToEnd, now: afterEnd), "Active subscription")
    }

    func testNoDatesFallBackToTheStats() throws {
        XCTAssertEqual(try line(none), "Renews Feb 10, 2030")
        XCTAssertEqual(try line(none, endsAt: nil), "Active subscription")
    }

    // MARK: - Every other plan

    /// `/auth/me` reads the website's row only. An App Store or Google Play plan must
    /// not get the dates of an old website subscription beside it.
    func testAStorePlanKeepsItsOwnDate() throws {
        for source in ["APPLE_APP_STORE", "GOOGLE_PLAY", "FREE_FLOOR", nil] {
            for keys in [withCredit, setToEnd] {
                XCTAssertEqual(try line(keys, source: source, endsAt: "2030-03-05T12:00:00.000Z"),
                               "Renews Mar 5, 2030", source ?? "no source")
            }
        }
    }

    /// As before this change.
    func testTheStatsAloneReadAsBefore() throws {
        func stats(_ plan: String, _ status: String?, _ endsAt: String?) -> String {
            PlanDateLine.text(plan: plan, status: status, source: nil, endsAt: endsAt, web: nil, now: now)
        }
        XCTAssertEqual(stats("SOVEREIGN", "active", end), "Renews Feb 10, 2030")
        XCTAssertEqual(stats("SOVEREIGN", "CANCELED", end), "Access until Feb 10, 2030")
        XCTAssertEqual(stats("SOVEREIGN", "ACTIVE", nil), "Active subscription")
        XCTAssertEqual(stats("SOVEREIGN", "ACTIVE", "2030-01-02T12:00:00Z"), "Active subscription")
        XCTAssertEqual(stats("SOVEREIGN", "EXPIRED", nil), "Free tier — upgrade for premium")
        for status in ["ACTIVE", nil] {
            XCTAssertEqual(stats("RECON", status, end), "Free tier — upgrade for premium")
        }
    }

    func testTheFreePlanNeverShowsADate() throws {
        XCTAssertEqual(try line(withCredit, plan: "recon"), "Free tier — upgrade for premium")
    }

    func testDatesInEveryFormTheBackendSends() {
        XCTAssertEqual(PlanDateLine.dateToShow("2030-02-10T12:00:00.000Z", now: now), "Feb 10, 2030")
        XCTAssertEqual(PlanDateLine.dateToShow("2030-02-10T12:00:00Z", now: now), "Feb 10, 2030")
        XCTAssertEqual(PlanDateLine.dateToShow(" 2030-02-10 ", now: now), "Feb 10, 2030")
        for raw in [nil, "", " ", "soon"] as [String?] {
            XCTAssertNil(PlanDateLine.dateToShow(raw, now: now), raw ?? "nil")
        }
    }

    // MARK: - Wiring

    /// ProfileView cannot be compiled into this bundle, so its call is read.
    func testTheProfileCardUsesTheLine() throws {
        // .../iosApp/BirdoVPNTests/PlanDatesTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("iosApp/Views/ProfileView.swift"), encoding: .utf8)
        for part in ["PlanDateLine.text(plan: plan,", "source: subscription?.source,",
                     "endsAt: subscription?.subscriptionEndsAt,", "web: authVM.user?.billing)", "Text(dateLine)"] {
            XCTAssertEqual(view.components(separatedBy: part).count - 1, 1, part)
        }
        for words in ["\"Renews ", "\"Access until ", "\"Expires "] {
            XCTAssertFalse(view.contains(words), "the card words its dates itself again: \(words)")
        }
    }
}
