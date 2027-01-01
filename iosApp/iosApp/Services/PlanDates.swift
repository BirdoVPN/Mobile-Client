import Foundation

// MR-3031 (owner 2026-12-13, MR-2396: "mirror the website"): the date line of the
// Profile tab's plan card.
//
// A subscription paid by card on the website can carry credit (vouchers, referral
// rewards, grants). The credit runs after the paid period, so access ends later than
// the next charge. `/vpn/stats` has one date only, the end of access, and the card
// printed that as "Renews". `/auth/me` has both.

/// The billing dates of the account's WEBSITE subscription, from `GET /auth/me`
/// (birdo-web, backend/src/payments/billing-dates.ts). A store subscription is never
/// in them. A backend from before these fields gives nil for the whole value.
struct BillingDates: Sendable, Equatable, Decodable {
    /// The next charge while the subscription renews. Once `cancelAtPeriodEnd` is
    /// set: when access ends, credit included.
    let nextBillingDate: String?
    let cancelAtPeriodEnd: Bool
    /// Only while it renews with credit: how many days run after the paid period.
    let creditDays: Int?
    /// Only while it renews with credit: when access ends if nothing is paid again.
    let accessUntil: String?
    /// MR-3089: false when nothing is charged on that day (a voucher, a referral
    /// reward, a grant, crypto). Nil from a backend before this field: it renews.
    var renews: Bool? = nil
}

/// MR-3088, MR-3089: what happens at the end of the plan, from `GET /vpn/stats`. A
/// store plan with auto-renew off, and a plan that nobody is charged for, are ACTIVE
/// there like a renewing one. It counts for every plan, the App Store's too.
struct PlanRenewal: Sendable, Equatable {
    /// The plan is set to end. Nil from a backend before these fields.
    let cancelAtPeriodEnd: Bool?
    /// It is charged again then. The backend leaves it out when it could not read it.
    let renews: Bool?
}

extension PlanRenewal: Decodable {
    private enum CodingKeys: String, CodingKey { case cancelAtPeriodEnd, renews }

    /// `try?`: a shape this build does not know must never cost the plan itself.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cancelAtPeriodEnd = (try? c.decodeIfPresent(Bool.self, forKey: .cancelAtPeriodEnd)) ?? nil
        renews = (try? c.decodeIfPresent(Bool.self, forKey: .renews)) ?? nil
    }
}

/// Foundation-only and compiled into BirdoVPNTests, which cannot host ProfileView.
enum PlanDateLine {
    /// The line under the plan's name.
    ///   - plan, status, source, endsAt, renewal: from `/vpn/stats`, which names the
    ///     plan and who sold it.
    ///   - web: from `/auth/me`. It counts only for a plan sold on the website: an
    ///     App Store or Google Play plan has its date in `endsAt` alone.
    ///   - webIsOld: `/auth/me` could not be read again, and `/vpn/stats` could
    ///     (MR-3312). Where the two disagree about whether the plan renews, `web`
    ///     does not count then.
    static func text(plan: String, status: String?, source: String?, endsAt: String?,
                     renewal: PlanRenewal?, web: BillingDates?, webIsOld: Bool = false,
                     now: Date = Date()) -> String {
        let isFree = plan.uppercased() == "RECON"
        let status = (status ?? "INACTIVE").uppercased()
        if !isFree, source == StorePurchaseGate.sourceWeb, let web,
           !(webIsOld && disagree(web, renewal)),
           let line = webLine(web, status: status, now: now) {
            return line
        }
        // MR-2260: a free plan never shows a date, and a past date is never shown.
        if !isFree, let date = dateToShow(endsAt, now: now) {
            // Canceled or expiring, set to end, or nothing is charged then: the date
            // is when access ENDS. Calling that "Renews" would be a lie.
            if status != "ACTIVE" || renewal?.cancelAtPeriodEnd == true || renewal?.renews == false {
                return "Access until \(date)"
            }
            // Not set to end, but the backend could not read whether it renews: no
            // word about the date is known to be true. (An older backend sends neither.)
            if renewal?.cancelAtPeriodEnd == nil || renewal?.renews != nil { return "Renews \(date)" }
        }
        return status == "ACTIVE" && !isFree ? "Active subscription" : "Free tier — upgrade for premium"
    }

    /// Does the newer `renewal` say something else than `web` about whether the plan
    /// renews? An answer that does not say contradicts nothing.
    private static func disagree(_ web: BillingDates, _ renewal: PlanRenewal?) -> Bool {
        guard let renewsNow = renews(renewal?.cancelAtPeriodEnd, renewal?.renews) else { return false }
        // `web` without the field counts as renewing, as in `webLine`.
        return renewsNow != (renews(web.cancelAtPeriodEnd, web.renews) ?? true)
    }

    /// Is anything charged at the plan's date? Nil when the backend did not say.
    private static func renews(_ cancelAtPeriodEnd: Bool?, _ renews: Bool?) -> Bool? {
        cancelAtPeriodEnd == true ? false : renews
    }

    private static func webLine(_ web: BillingDates, status: String, now: Date) -> String? {
        guard let date = dateToShow(web.nextBillingDate, now: now) else {
            // The charge date has gone, and the credit still gives access.
            return dateToShow(web.accessUntil, now: now).map { "Access until \($0)" }
        }
        if web.cancelAtPeriodEnd { return "Access until \(date)" }
        // PAST_DUE and anything else that does not renew, as on the website.
        guard status == "ACTIVE" || status == "TRIALING" else { return "Expires \(date)" }
        if web.renews == false { return "Access until \(date)" }
        guard let days = web.creditDays, days > 0 else { return "Renews \(date)" }
        return "Renews \(date), then \(days) \(days == 1 ? "day" : "days") of credit"
    }

    /// ISO instant or plain date as "MMM d, yyyy" in the device's time zone (Android
    /// `formatRenewalDate`); nil when there is none, when it cannot be read, and for
    /// a day that has gone (MR-2260).
    static func dateToShow(_ raw: String?, now: Date = Date()) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        guard let date = parseInstantOrDate(raw) else { return nil }
        if date < Calendar.current.startOfDay(for: now) { return nil }
        let formatter = DateFormatter()
        // Fixed-format string ⇒ fixed locale + Gregorian calendar, or users on
        // non-Gregorian device calendars see a wrong date (twin of LimitView).
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "MMM d, yyyy"
        return formatter.string(from: date)
    }

    private static func parseInstantOrDate(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: raw) { return date }
        // Plain "yyyy-MM-dd" (or a date-time whose time part failed above).
        let dayOnly = DateFormatter()
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.dateFormat = "yyyy-MM-dd"
        return dayOnly.date(from: String(raw.prefix(while: { $0 != "T" })))
    }
}
