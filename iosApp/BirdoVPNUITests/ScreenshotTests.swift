import XCTest

/// Captures App Store screenshots by driving the real app, on iOS and on macOS.
///
/// This is the only way to produce them: `simctl` cannot tap, and on macOS
/// `screencapture` over SSH cannot reach the window server, and installing the
/// signed .pkg locally needs root. XCUITest sidesteps all three by launching the
/// app in the console GUI session.
///
/// Screenshots are emitted as XCTAttachments with `.keepAlways`, so they survive
/// into the .xcresult bundle whether or not the test passes. `xcresulttool`
/// extracts them afterwards.
///
/// GUEST, FROM THE FIRST START TO THE LAST PICTURE. The app opens on its tab
/// shell without an account (App Store guideline 5.1.1(v)), and every screen
/// below can be read that way. So this test has no account: it never signs in,
/// it types nothing, and it needs no secret. `Page` lists the only two controls
/// it presses. Never add Connect or a place in the list: both set up an account.
final class ScreenshotTests: XCTestCase {

    private var app: XCUIApplication!

    /// What stays unreached, so that one run names every screen that is missing.
    private var missed: [String] = []

    /// The only controls this test presses, by the words on them.
    private enum Page: String {
        case locations = "Browse locations"
        case settings = "Settings"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        launch(killSwitch: false)
    }

    /// `killSwitch` is off for Home only: with it on and no tunnel up, Home names
    /// the switch's state across the hero shot. That is correct behaviour and must
    /// stay the shipping default, it just makes for a storefront image that reads
    /// as an error state. Settings is shown as a new user has it, with it on.
    private func launch(killSwitch: Bool) {
        if app != nil { app.terminate() }
        app = XCUIApplication()
        // The consent gate is a modal with no identifier stable enough to tap
        // reliably across layouts, and it blocks every screen behind it. The app
        // reads this exact key on launch, so pre-setting it is both the least
        // brittle route and the one that matches what a returning user sees.
        app.launchArguments += ["-gdpr_consented", "YES"]
        // Consent is versioned (ConsentRecord, owner item 38): a bare `YES`
        // now reads as an acceptance of the OLD disclosure and re-shows it.
        app.launchArguments += ["-gdpr_consent_version", "2"]
        app.launchArguments += ["-kill_switch", killSwitch ? "YES" : "NO"]
        app.launch()
    }

    // MARK: - Platform shims

    /// AppKit has no touch, so the same gesture is `click()` on macOS and
    /// `tap()` on iOS.
    private func press(_ element: XCUIElement) {
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }

    /// Attach a screenshot under a name the extraction step can recognise.
    ///
    /// On macOS this captures the app's window rather than the whole display, so
    /// the runner's desktop and menu bar stay out of the shot. Without a window
    /// it takes what there is: that picture is evidence of a failed start.
    /// PNG data rather than the screenshot itself, so the attachment is lossless
    /// whatever XCTest's default is: scripts/pad_mac_screenshots.py reads PNG.
    private func capture(_ name: String) {
        #if os(macOS)
        let window = app.windows.firstMatch
        let picture = window.exists ? window.screenshot() : app.screenshot()
        #else
        let picture = app.screenshot()
        #endif
        let shot = XCTAttachment(data: picture.pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Asks `found` twice a second until it answers yes, or says no at the end.
    private func wait(_ seconds: TimeInterval, until found: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !found() {
            if Date() >= deadline { return false }
            usleep(500_000)
        }
        return true
    }

    /// The control with exactly these words, or a button that holds them among
    /// others ("Browse locations" and the number of cities are one button).
    ///
    /// SwiftUI picks different element types on each platform: a `TabView` is a
    /// button row on iOS but radio buttons or tabs on macOS, and a button's words
    /// are its label on iOS but may be texts of their own on macOS.
    private func control(_ words: String) -> XCUIElement? {
        for query in [app.buttons, app.radioButtons, app.tabs, app.staticTexts] {
            let element = query[words].firstMatch
            if element.exists { return element }
        }
        let holding = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
        return holding.exists ? holding : nil
    }

    /// Whether any element shows `words`. macOS keeps a plain text in `value`.
    private func shows(_ words: String) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch.exists
            || app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", words)).firstMatch.exists
    }

    /// Opens `page` and waits for the words that only that page has.
    private func open(_ page: Page, showing words: String) -> Bool {
        guard wait(15, until: { control(page.rawValue) != nil }), let entry = control(page.rawValue) else { return false }
        press(entry)
        return wait(30, until: { shows(words) })
    }

    /// Home names the way in ("Sign in") only while no account is on the device.
    private func isGuestHome() -> Bool {
        wait(30, until: { app.buttons["home_sign_in"].exists })
    }

    /// Notes a screen that did not come, with what was there instead. The job
    /// prints these lines ("UI test diagnostics"): without them a run on a
    /// machine nobody can look at says only that something was missing.
    private func miss(_ what: String) {
        missed.append(what)
        app.debugDescription.split(separator: "\n").forEach { print("UI| \($0)") }
    }

    // MARK: - The pictures

    func testCaptureAppStoreScreenshots() throws {
        // Record the launch state unconditionally. On a platform being driven
        // for the first time this is the only evidence of where it stopped if
        // the queries below find nothing.
        capture("00-launch")

        guard isGuestHome() else {
            capture("99-stuck")
            miss("Home as a guest")
            return XCTFail("The app did not open as a guest: Home has no \"Sign in\" button")
        }

        // ── Home / Connect ────────────────────────────────────────────────────
        // The number of cities is there once the public list has loaded, and the
        // globe then marks them. It animates in; let it settle rather than
        // catching a half-drawn first frame.
        if wait(60, until: { shows(" cities") }) {
            sleep(12)
            capture("01-connect")
        } else {
            miss("the number of cities on Home")
        }

        // ── The list of places ────────────────────────────────────────────────
        // Only opened. A press on a place would set up an account.
        if open(.locations, showing: "Browsing the network.") {
            sleep(5)
            capture("02-servers")
        } else {
            miss("the list of places")
        }

        // ── Settings ──────────────────────────────────────────────────────────
        // From a fresh start, so it does not depend on the way back.
        launch(killSwitch: true)
        if isGuestHome(), open(.settings, showing: "Quantum Protection") {
            sleep(4)
            capture("03-settings")
        } else {
            miss("Settings")
        }

        XCTAssertEqual(missed, [], "These screens did not come")
    }
}
