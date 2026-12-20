import XCTest

/// MR-3146: nine small fixes that are in the app, each held by one test here,
/// so that a later change cannot take one away unnoticed.
///
/// The fixes stand in files that cannot be compiled into this un-hosted bundle
/// (views, view models, the network client, the PacketTunnel extension), or do
/// something that nothing can read back (the pasteboard's options). So these
/// tests read the source, as RelayRetryTests and TunnelRouteContractGuardTests
/// do: the code only, comments blanked (SwiftSourceScan). A test that turns red
/// because a name changed needs a look at the fix it names, then the new name.
final class EarlierFixesTests: XCTestCase {

    // MARK: - Sign-in and account

    /// "Invalid verification code" only when the server refused the code. No
    /// network, a server error or too many attempts say what they are, or the
    /// user types a right code again and again.
    func testAWrongTwoFactorCodeIsSaidOnlyWhenTheServerRefusedIt() throws {
        let auth = try code("iosApp/ViewModels/AuthViewModel.swift")
        let verify = try member("func verifyTwoFactor() {", in: auth)
        let handler = squashed(try after("} catch {", in: verify))
        XCTAssertTrue(handler.contains("""
            if Self.isCredentialRejection(error) { self.error = "Invalid verification code. Please try again." } \
            else { self.error = mapAuthError( error, fallback: "Invalid verification code. Please try again.") }
            """), handler)
        XCTAssertEqual(count("self.error = ", in: handler), 2, "another way to a sentence in the handler")

        // Refused means 401, whichever way the client heard it.
        let refused = squashed(try member("private static func isCredentialRejection(_ error: Error) -> Bool {", in: auth))
        XCTAssertEqual(count("return true", in: refused), 1)
        XCTAssertTrue(refused.contains("case .unauthorized: return true"))
        XCTAssertEqual(count("== ", in: refused), count("== 401", in: refused), "another status counts as a refusal")
        let words = try member("private func mapAuthError(_ error: Error, fallback: String) -> String {", in: auth)
        XCTAssertTrue(words.contains("\"No internet connection.\""))
        XCTAssertTrue(words.contains("\"Too many attempts. Please wait a moment.\""))
    }

    /// The account number is all that it takes to sign in. A copy of it stays
    /// on this device and goes after a minute; a plain copy goes to the user's
    /// other devices and stays.
    func testTheAccountNumberIsCopiedForThisDeviceAndOneMinute() throws {
        let copy = squashed(try member("static func copySensitive(", in: try code("iosApp/Platform/PlatformCompat.swift")))
        XCTAssertTrue(copy.contains("ttl: TimeInterval = 60)"), copy)
        XCTAssertTrue(copy.contains(".localOnly: true,"), "the copy goes to the user's other devices")
        XCTAssertTrue(copy.contains(".expirationDate: Date().addingTimeInterval(ttl),"), "the copy stays")
        XCTAssertFalse(copy.contains("UIPasteboard.general.string"), "a plain copy has neither limit")
        // The Mac has no such limits: there the copy is marked as a secret.
        XCTAssertTrue(copy.contains("org.nspasteboard.ConcealedType"))

        XCTAssertTrue(try code("iosApp/Views/LoginView.swift").contains("Clipboard.copySensitive(id)"))
        XCTAssertTrue(try code("iosApp/Views/ProfileView.swift").contains("Clipboard.copySensitive(number)"))
        for (path, code) in try files("iosApp") {
            if path != "iosApp/Platform/PlatformCompat.swift" {
                XCTAssertFalse(code.contains("Pasteboard.general"), "\(path) writes to the pasteboard itself")
            }
            // What the user may copy plainly: the failure report, which names nobody.
            let plain = path == "iosApp/Views/SettingsView.swift" ? count("Clipboard.copy(report.text)", in: code) : 0
            XCTAssertEqual(count("Clipboard.copy(", in: code), plain, "\(path): a plain copy. Is it no secret?")
        }
    }

    /// Requests run side by side, and each asks for the device's identity.
    func testTheCachedDeviceIdentityIsReadAndWrittenUnderItsLock() throws {
        let client = try code("iosApp/Services/APIClient.swift")
        XCTAssertTrue(client.contains("private let deviceContextLock = NSLock()"))
        XCTAssertTrue(client.contains(
            "get { deviceContextLock.lock(); defer { deviceContextLock.unlock() }; return _cachedDeviceContext }"))
        XCTAssertTrue(client.contains(
            "set { deviceContextLock.lock(); defer { deviceContextLock.unlock() }; _cachedDeviceContext = newValue }"))
        XCTAssertEqual(count("_cachedDeviceContext", in: client), 3, "declared, read and written: a use beside the lock")
    }

    /// At a cold start the app lock is asked twice. The second must not put
    /// another Face ID prompt on top of the first.
    func testTheAppLockAsksOneAtATime() throws {
        let gate = try code("iosApp/Views/BiometricGate.swift")
        let ask = squashed(try member("private func authenticate() {", in: gate))
        XCTAssertTrue(ask.contains("guard enabled, locked, !authInFlight else { return } authInFlight = true"), ask)
        // Free again as soon as the prompt has ended, before any way out.
        XCTAssertTrue(ask.contains("""
            let outcome = await DeviceOwnerAuth.authenticate(reason: "Unlock BirdoVPN") authInFlight = false
            """), ask)
        XCTAssertEqual(count("authInFlight = ", in: gate), 3, "declared, taken and given back")
        XCTAssertEqual(count("DeviceOwnerAuth.authenticate(", in: gate), 1, "a prompt beside the one that waits its turn")
        XCTAssertFalse(gate.contains("LAContext"), "a prompt of the gate's own")
    }

    // MARK: - What the user reads

    /// "Resets Jul 31" is a fixed format, so it needs a fixed locale and
    /// calendar: with the phone's own, another calendar shows another day.
    func testTheResetDateHasAFixedLocaleAndCalendar() throws {
        let limit = try code("iosApp/Views/LimitView.swift")
        let reset = squashed(try member("private static func formatResetDate(_ iso: String?) -> String? {", in: limit))
        XCTAssertTrue(reset.contains("""
            let formatter = DateFormatter() formatter.locale = Locale(identifier: "en_US_POSIX") \
            formatter.calendar = Calendar(identifier: .gregorian) formatter.dateFormat = "MMM d"
            """), reset)
        // The same slip in any other file: each fixed format has its locale.
        for (path, code) in try files("iosApp") {
            XCTAssertEqual(count(".dateFormat = ", in: code), count(".locale = Locale(identifier: \"en_US_POSIX\")", in: code),
                           "\(path): a fixed date format without the fixed locale")
        }
    }

    func testABuildWithoutAVersionReadsUnknown() {
        XCTAssertEqual(ClientIdentity.displayVersion(nil), "unknown")
        XCTAssertEqual(ClientIdentity.displayVersion(""), "unknown")
        XCTAssertEqual(ClientIdentity.displayVersion("1.4.41"), "1.4.41")
    }

    func testSettingsShowsTheVersionThatWay() throws {
        let settings = squashed(try code("iosApp/Views/SettingsView.swift"))
        XCTAssertTrue(settings.contains("ClientIdentity.displayVersion("
            + "Bundle.main.infoDictionary?[\"CFBundleShortVersionString\"] as? String)"))
        XCTAssertFalse(settings.contains("?? \"1."), "a version that this build is not")
    }

    // MARK: - The tunnel

    /// The heartbeat names this build's version or says that it has none. An
    /// invented "1.0.0" looks like a real, very old one.
    func testTheHeartbeatNeverInventsAVersion() throws {
        let manager = try code("iosApp/Services/VPNManager.swift")
        let version = squashed(try member("private static func heartbeatClientVersion() -> String {", in: manager))
        XCTAssertTrue(version.contains("return (raw?.isEmpty == false) ? raw! : \"0.0.0-unknown\""), version)
        XCTAssertEqual(count("\"hb-client-version\"", in: manager), count("Self.heartbeatClientVersion()", in: manager),
                       "a version that does not come from there")
        // The extension reads it at the start and at a change of server.
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        XCTAssertTrue(provider.contains(
            "let heartbeatClientVersion = (rawHbVersion?.isEmpty == false) ? rawHbVersion! : \"0.0.0-unknown\""))
        XCTAssertTrue(provider.contains(
            "let clientVersion = (rawVersion?.isEmpty == false) ? rawVersion! : \"0.0.0-unknown\""))
        XCTAssertEqual(count("\"hb-client-version\"", in: provider), 2, "a third place reads the version")
        for text in [manager, provider] {
            XCTAssertFalse(text.contains("\"1.0.0\""))
        }
    }

    /// Written by NetworkExtension's callbacks, read by the heartbeat's task.
    func testTheTunnelsStartTimeIsReadAndWrittenUnderTheLock() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        XCTAssertTrue(provider.contains("private let heartbeatLock = NSLock()"))
        XCTAssertTrue(provider.contains(
            "get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _tunnelStartedAt }"))
        XCTAssertTrue(provider.contains(
            "set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _tunnelStartedAt = newValue }"))
        // The one other use takes the lock itself. Its early way out unlocks and returns, so it is left out here.
        let act = squashed(try member("private func actOnHeartbeat(", in: provider))
        let locked = try after("heartbeatLock.lock()", in: act)
            .replacingOccurrences(of: "else { heartbeatLock.unlock() return }", with: "")
        let unlock = try XCTUnwrap(locked.range(of: "heartbeatLock.unlock()"))
        XCTAssertEqual(count("_tunnelStartedAt", in: String(locked[..<unlock.lowerBound])), 1, "read beside the lock")
        XCTAssertEqual(count("_tunnelStartedAt", in: provider), 4, "a use beside the lock")
    }

    /// The adapter's errors can carry the address of the server the user chose.
    /// They are logged as private, and the reason that is kept for the app has
    /// the error's name only.
    func testAnErrorOfTheTunnelIsNeverLoggedPublicly() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let record = try member("private func recordFailure(_ reason: String) {", in: provider)
        XCTAssertTrue(record.contains("os_log(\"Tunnel start failed: %{private}@\", log: log, type: .error, reason)"), record)
        for call in calls("recordFailure", in: provider) {
            XCTAssertEqual(count("\\(", in: call), count("\\(Self.errorDiscriminant(", in: call),
                           "more than the error's name: \(call)")
            XCTAssertFalse(call.contains("describing"), "more than the error's name: \(call)")
        }
        // The name and nothing that the error carries.
        let name = squashed(try member("private static func errorDiscriminant(_ error: Error) -> String {", in: provider))
        XCTAssertTrue(name.contains("return \"\\(type(of: error)).\\(caseName)\""), name)
        XCTAssertTrue(name.contains("return String(describing: type(of: error))"), name)
        XCTAssertEqual(count("return ", in: name), 2, name)

        var withAnError = 0
        for call in calls("os_log", in: provider) {
            let told = call.replacingOccurrences(of: "type: .error", with: "")
            guard told.range(of: #"\b(error|adapterError)\b"#, options: .regularExpression) != nil else { continue }
            withAnError += 1
            XCTAssertFalse(call.contains("%{public}"), "a tunnel error in the public log: \(call)")
        }
        XCTAssertGreaterThanOrEqual(withAnError, 3, "the start, the stop and the change of server: the scan finds nothing")
    }

    /// One subsystem for all of the extension, so that a filter on it shows
    /// every line, the one about a dead tunnel included.
    func testEveryLineOfTheExtensionGoesToItsOwnLog() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        XCTAssertTrue(provider.contains("private let log = OSLog(subsystem: \"app.birdo.vpn.tunnel\", category: \"tunnel\")"))
        XCTAssertTrue(calls("os_log", in: provider).contains { $0.contains("Data plane dead: ") })
        var lines = 0
        for (path, code) in try files("PacketTunnel") {
            for call in calls("os_log", in: code) {
                lines += 1
                // In a closure that can outlive the provider, `.default` stands in for a log that is gone.
                XCTAssertNotNil(call.range(of: #"\blog: ((self\.)?log|self\?\.log \?\? \.default)[,)]"#,
                                           options: .regularExpression), "\(path): \(call)")
            }
        }
        XCTAssertGreaterThan(lines, 20, "the scan finds too few lines")
    }

    // MARK: - Reading the sources

    /// iosApp/, from this file's own path (iosApp/BirdoVPNTests/...).
    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The file's code, comments blanked; CRLF read as LF (PacketTunnelProvider.swift is CRLF).
    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// Every Swift file under `folder`, by its path.
    private func files(_ folder: String) throws -> [(path: String, code: String)] {
        let walk = try XCTUnwrap(FileManager.default.enumerator(atPath: iosRoot.appendingPathComponent(folder).path))
        let paths = walk.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted()
        XCTAssertFalse(paths.isEmpty, "no Swift file in \(folder)")
        return try paths.map { (path: "\(folder)/\($0)", code: try code("\(folder)/\($0)")) }
    }

    /// From `start` to the end of that member (`\n    }`), failing when absent.
    private func member(_ start: String, in text: String,
                        file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "not found: \(start)", file: file, line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }", range: from.upperBound..<text.endIndex),
                               "no end after: \(start)", file: file, line: line)
        return String(text[from.lowerBound..<to.upperBound])
    }

    private func after(_ marker: String, in text: String,
                       file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let at = try XCTUnwrap(text.range(of: marker), "not found: \(marker)", file: file, line: line)
        return String(text[at.upperBound...])
    }

    /// Every call of `name`, from its name to the parenthesis that closes it.
    /// A parenthesis in a string does not count.
    private func calls(_ name: String, in text: String) -> [String] {
        var found: [String] = []
        var rest = text[...]
        while let start = rest.range(of: name + "(") {
            var end = start.upperBound
            var depth = 1, quoted = false, escaped = false
            while end < rest.endIndex, depth > 0 {
                let c = rest[end]
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    quoted.toggle()
                } else if !quoted, c == "(" {
                    depth += 1
                } else if !quoted, c == ")" {
                    depth -= 1
                }
                end = rest.index(after: end)
            }
            found.append(String(rest[start.lowerBound..<end]))
            rest = rest[end...]
        }
        return found
    }

    /// Every run of white space as one space.
    private func squashed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }
}
