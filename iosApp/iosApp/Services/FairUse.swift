import Foundation

/// MR-3029 (owner, 2026-11-13): "unlimited" is never said without its limits:
/// fair use, the number of devices and the blocked ports. The words are the
/// website's (`unlimitedQualifier` in birdo-web lib/plans.ts). The Android app
/// is meant to say the same. FairUseTests fails on an "unlimited" without them.
enum FairUse {
    /// Section 2 of the Terms, which names the blocked ports. The website's note
    /// links to the same place.
    static let termsURL = URL(string: "https://birdo.app/terms#2-description-of-service")!

    /// On its own line, under the claim (`FairUseNote`).
    static func sentence(devices: Int) -> String {
        "Fair use; \(upTo(devices)); some ports blocked (see Terms)"
    }

    /// Right after the claim, inside a sentence.
    static func clause(devices: Int) -> String {
        "(fair use; \(upTo(devices)); some ports blocked, see Terms)"
    }

    /// A paid plan card's data line. `devices` is what a new buyer gets.
    static func planFeature(devices: Int) -> String {
        "Unlimited data \(clause(devices: devices))"
    }

    /// Whether a card's line sends the reader to the Terms, so a tap opens them.
    static func pointsToTerms(_ line: String) -> Bool {
        line.hasSuffix("see Terms)")
    }

    private static func upTo(_ devices: Int) -> String {
        devices == 1 ? "up to 1 device" : "up to \(devices) devices"
    }
}
