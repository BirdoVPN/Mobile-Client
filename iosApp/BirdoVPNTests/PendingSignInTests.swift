import XCTest

/// MR-1041: the one-time secret of a web sign-in does not stay in the app's
/// settings after the app was killed in the middle of it.
///
/// The settings are a throwaway suite. That the app clears them at its start,
/// and that SSOService keeps nothing of its own, is read from the source:
/// neither file can be compiled into this bundle.
final class PendingSignInTests: XCTestCase {

    /// The names that installed versions have used. They may not change: a
    /// leftover under an old name would stay for ever.
    private let keys = ["sso_code_verifier", "sso_state", "sso_saved_at"]

    private let suite = "PendingSignInTests"
    private var defaults: UserDefaults!
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Before this fix only the next web sign-in looked at a leftover.
    func testTheAppClearsALeftoverAtItsStart() throws {
        let app = try source("iosApp/BirdoVPNApp.swift")
        let from = try XCTUnwrap(app.range(of: "    init() {\n"), "the app has no init")
        let to = try XCTUnwrap(app.range(of: "\n    }\n", range: from.upperBound..<app.endIndex))
        let lines = app[from.upperBound..<to.lowerBound].split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertTrue(lines.contains("PendingSignIn.clear()"),
                      "a sign-in that was cut off leaves its secret in the settings")
    }

    func testClearRemovesWhatAnInstalledVersionLeft() {
        for key in keys { defaults.set("left", forKey: key) }
        PendingSignIn.clear(in: defaults)
        for key in keys { XCTAssertNil(defaults.object(forKey: key), key) }
    }

    func testClearRemovesWhatSaveWrote() {
        PendingSignIn.save(verifier: "v", state: "s", in: defaults, now: start)
        for key in keys { XCTAssertNotNil(defaults.object(forKey: key), key) }
        PendingSignIn.clear(in: defaults)
        for key in keys { XCTAssertNil(defaults.object(forKey: key), key) }
    }

    func testASignInIsReadBackForTenMinutes() throws {
        XCTAssertNil(PendingSignIn.saved(in: defaults, now: start))
        PendingSignIn.save(verifier: "v", state: "s", in: defaults, now: start)
        for age in [0, 60, 600] as [TimeInterval] {
            let saved = try XCTUnwrap(PendingSignIn.saved(in: defaults, now: start + age), "\(age) s")
            XCTAssertEqual(saved.verifier, "v")
            XCTAssertEqual(saved.state, "s")
        }
        // Too old, and a clock that was set back.
        XCTAssertNil(PendingSignIn.saved(in: defaults, now: start + 601))
        XCTAssertNil(PendingSignIn.saved(in: defaults, now: start - 1))
    }

    func testSSOServiceKeepsNothingOfItsOwn() throws {
        let service = try source("iosApp/Services/SSOService.swift")
        XCTAssertFalse(service.contains("UserDefaults"), "it has settings of its own again")
        XCTAssertTrue(service.contains("PendingSignIn.save("))
        XCTAssertTrue(service.contains("PendingSignIn.clear()"))
    }
}
