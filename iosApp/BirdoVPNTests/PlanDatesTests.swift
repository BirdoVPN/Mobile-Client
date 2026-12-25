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
                      renewal: PlanRenewal? = nil, webIsOld: Bool = false, now: Date? = nil) throws -> String {
        PlanDateLine.text(plan: plan, status: status, source: source, endsAt: endsAt, renewal: renewal,
                          web: try profile(keys).billing, webIsOld: webIsOld, now: now ?? self.now)
    }

    /// As VpnStats reads it: from the whole answer of `/vpn/stats`.
    private func renewal(_ keys: String) throws -> PlanRenewal {
        let body = #"{"plan":"OPERATIVE","status":"ACTIVE","subscriptionEndsAt":"\#(end)""# + keys + "}"
        return try JSONDecoder().decode(PlanRenewal.self, from: Data(body.utf8))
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

    /// MR-3089: a voucher, a referral reward, a grant or crypto is ACTIVE like a card
    /// subscription, and nothing is charged at its end.
    func testAWebsitePlanNobodyIsChargedForSaysWhenAccessEnds() throws {
        let notCharged = noCredit + #","renews":false"#
        XCTAssertEqual(try profile(notCharged).billing?.renews, false)
        XCTAssertEqual(try line(notCharged), "Access until Feb 10, 2030")
        XCTAssertEqual(try line(notCharged, status: "TRIALING"), "Access until Feb 10, 2030")
        XCTAssertEqual(try line(notCharged, status: "PAST_DUE"), "Expires Feb 10, 2030")
        XCTAssertEqual(try line(noCredit + #","renews":true"#), "Renews Feb 10, 2030")
        XCTAssertEqual(try line(withCredit + #","renews":true"#), "Renews Jan 31, 2030, then 10 days of credit")
    }

    // MARK: - A profile that could not be read again (MR-3312)

    /// Cancelled on the website, and only `/vpn/stats` could be read again.
    func testACancelledPlanDoesNotRenewBecauseTheProfileIsOld() throws {
        // Each of the two fields is enough.
        for keys in [#","cancelAtPeriodEnd":true,"renews":false"#, #","cancelAtPeriodEnd":true"#,
                     #","cancelAtPeriodEnd":false,"renews":false"#] {
            XCTAssertEqual(try line(withCredit, renewal: try renewal(keys), webIsOld: true), "Access until Feb 10, 2030", keys)
        }
    }

    /// The other way round: the plan was resumed, or a voucher gave way to a subscription.
    func testAResumedPlanDoesNotEndBecauseTheProfileIsOld() throws {
        let renewsNow = try renewal(#","cancelAtPeriodEnd":false,"renews":true"#)
        XCTAssertEqual(try line(setToEnd, renewal: renewsNow, webIsOld: true), "Renews Feb 10, 2030")
        XCTAssertEqual(try line(noCredit + #","renews":false"#, renewal: renewsNow, webIsOld: true), "Renews Feb 10, 2030")
    }

    /// An old profile still knows the next charge and the credit, which `/vpn/stats` does not send.
    func testAnOldProfileThatAgreesKeepsItsDates() throws {
        let renewsNow = try renewal(#","cancelAtPeriodEnd":false,"renews":true"#)
        let endsNow = try renewal(#","cancelAtPeriodEnd":true,"renews":false"#)
        let credit = "Renews Jan 31, 2030, then 10 days of credit"
        XCTAssertEqual(try line(withCredit, renewal: renewsNow, webIsOld: true), credit)
        XCTAssertEqual(try line(setToEnd, renewal: endsNow, webIsOld: true), "Access until Feb 10, 2030")
        // The backend did not say whether it renews: nothing contradicts the profile.
        for silent in [nil, try renewal(""), try renewal(#","cancelAtPeriodEnd":false"#)] {
            XCTAssertEqual(try line(withCredit, renewal: silent, webIsOld: true), credit)
        }
    }

    /// Both were read: the profile has the dates, whichever answer came first.
    func testAProfileThatWasReadAgainIsNotDoubted() throws {
        let endsNow = try renewal(#","cancelAtPeriodEnd":true,"renews":false"#)
        XCTAssertEqual(try line(withCredit, renewal: endsNow), "Renews Jan 31, 2030, then 10 days of credit")
    }

    // MARK: - Every other plan

    /// MR-3088: with auto-renew off a store plan stays ACTIVE until its end.
    func testAStorePlanWithAutoRenewOffSaysWhenAccessEnds() throws {
        let off = try renewal(#","cancelAtPeriodEnd":true,"renews":false"#)
        let on = try renewal(#","cancelAtPeriodEnd":false,"renews":true"#)
        for source in ["APPLE_APP_STORE", "GOOGLE_PLAY"] {
            // `/auth/me` says that an old website subscription renews: not this plan.
            XCTAssertEqual(try line(withCredit, source: source, renewal: off), "Access until Feb 10, 2030", source)
            XCTAssertEqual(try line(setToEnd, source: source, renewal: on), "Renews Feb 10, 2030", source)
        }
    }

    /// Each of the two fields is enough, also for a website plan without its dates.
    func testTheStatsSayWhenAccessEnds() throws {
        for keys in [#","cancelAtPeriodEnd":true"#, #","cancelAtPeriodEnd":false,"renews":false"#, #","renews":false"#] {
            XCTAssertEqual(try line(none, renewal: try renewal(keys)), "Access until Feb 10, 2030", keys)
        }
        XCTAssertEqual(try line(none, plan: "RECON", renewal: try renewal(#","cancelAtPeriodEnd":false,"renews":false"#)),
                       "Free tier — upgrade for premium")
    }

    /// The backend leaves `renews` out when it could not read it: then no date is named.
    func testWhenTheServerCannotTellTheLineNamesNoDate() throws {
        let unknown = try renewal(#","cancelAtPeriodEnd":false"#)
        XCTAssertEqual(unknown, PlanRenewal(cancelAtPeriodEnd: false, renews: nil))
        XCTAssertEqual(try line(none, source: "APPLE_APP_STORE", renewal: unknown), "Active subscription")
    }

    /// An older backend, or a shape this build does not know, reads as before.
    func testAnOlderStatsAnswerStillRenews() throws {
        for keys in ["", #","cancelAtPeriodEnd":null,"renews":null"#, #","cancelAtPeriodEnd":"no","renews":{}"#] {
            let old = try renewal(keys)
            XCTAssertEqual(old, PlanRenewal(cancelAtPeriodEnd: nil, renews: nil), keys)
            XCTAssertEqual(try line(none, source: "APPLE_APP_STORE", renewal: old), "Renews Feb 10, 2030", keys)
        }
    }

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
            PlanDateLine.text(plan: plan, status: status, source: nil, endsAt: endsAt, renewal: nil,
                              web: nil, now: now)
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

    /// ProfileView and APIClient cannot be compiled into this bundle, so they are read.
    func testTheProfileCardUsesTheLine() throws {
        // .../iosApp/BirdoVPNTests/PlanDatesTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("iosApp/Views/ProfileView.swift"), encoding: .utf8)
        for part in ["PlanDateLine.text(plan: plan,", "source: subscription?.source,",
                     "endsAt: subscription?.subscriptionEndsAt,", "renewal: subscription?.renewal,",
                     "web: authVM.user?.billing,", "webIsOld: authVM.userIsOld && vpnVM.subscriptionError == nil)",
                     "Text(dateLine)"] {
            XCTAssertEqual(view.components(separatedBy: part).count - 1, 1, part)
        }
        let client = try String(contentsOf: root.appendingPathComponent("iosApp/Services/APIClient.swift"), encoding: .utf8)
        XCTAssertEqual(client.components(separatedBy: "renewal = try? PlanRenewal(from: decoder)").count - 1, 1)
        for words in ["\"Renews ", "\"Access until ", "\"Expires "] {
            XCTAssertFalse(view.contains(words), "the card words its dates itself again: \(words)")
        }
    }

    /// AuthViewModel cannot be compiled into this bundle either. The mark is set by a
    /// failed read, ends with the profile it was made for, and an answer for another
    /// session changes nothing.
    func testAFailedReadMarksTheProfileAsOld() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: root.appendingPathComponent("iosApp/ViewModels/AuthViewModel.swift"), encoding: .utf8)
        let model = SwiftSourceScan.code(file).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(model.contains("@Published private(set) var user: UserProfile? { didSet { userIsOld = false } }"))
        XCTAssertEqual(model.components(separatedBy: "userIsOld = ").count - 1, 3, "somebody else sets the mark")
        let start = try XCTUnwrap(model.range(of: "func refreshProfile() async {"))
        let end = try XCTUnwrap(model.range(of: "func refreshStats()", range: start.upperBound..<model.endIndex))
        let refresh = String(model[start.lowerBound..<end.lowerBound])
        for part in ["let session = sessionEpoch do { let profile = try await api.fetchProfile() "
                        + "guard session == sessionEpoch else { return } applyProfile(profile) }",
                     "catch { guard session == sessionEpoch else { return } "
                        + "if !logoutIfUnauthorized(error) { userIsOld = user != nil } }"] {
            XCTAssertTrue(refresh.contains(part), refresh)
        }
    }
}
