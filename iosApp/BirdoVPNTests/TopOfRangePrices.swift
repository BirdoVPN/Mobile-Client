import Foundation

/// MR-2874 (lead ruling 2026-12-07 03:50Z, review of #718): the longest
/// plausible localized prices. There is no VND/IDR price table, so these are
/// NOT real prices: they are top-of-range amounts (7 digits, and an optional
/// 6-digit case) in the two currencies whose prices run longest. Each is
/// formatted at runtime exactly as StoreKit's `displayPrice` is
/// (`Decimal.FormatStyle.Currency` for the currency and the storefront's
/// locale), so the separators and the no-break spaces are Foundation's own,
/// never typed by hand.
enum TopOfRangePrices {
    struct Entry {
        /// How the tests name it, e.g. "top-of-range 7-digit VND".
        let name: String
        /// ISO 4217.
        let currency: String
        /// The storefront's locale.
        let locale: String
        let amount: Decimal
        let period: StoreBillingPeriod

        /// The amount as StoreKit would show it.
        var displayPrice: String {
            amount.formatted(.currency(code: currency).locale(Locale(identifier: locale)))
        }

        var parts: StorePriceParts {
            StorePriceParts(amount: displayPrice, period: period.priceSuffix)
        }
    }

    static let sevenDigit: [Entry] = [
        Entry(name: "top-of-range 7-digit VND", currency: "VND", locale: "vi_VN", amount: 9_999_000, period: .yearly),
        Entry(name: "top-of-range 7-digit IDR", currency: "IDR", locale: "id_ID", amount: 9_999_000, period: .yearly),
    ]

    static let sixDigit: [Entry] = [
        Entry(name: "top-of-range 6-digit VND", currency: "VND", locale: "vi_VN", amount: 999_000, period: .yearly),
        Entry(name: "top-of-range 6-digit IDR", currency: "IDR", locale: "id_ID", amount: 999_000, period: .yearly),
    ]

    static var all: [Entry] { sevenDigit + sixDigit }
}
