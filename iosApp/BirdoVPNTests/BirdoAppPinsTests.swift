import Security
import XCTest

/// MR-3253: the birdo.app pins this app ships, run against the CAs' own
/// certificates.
///
/// scripts/check-cert-pins.sh proves that the copies of the pin set are equal.
/// It cannot prove that a pin is the key of the certificate it is named after,
/// nor that Apple's evaluation, followed by the app's own decision
/// (`PinnedTrust`), accepts the chains the set was widened for. This does.
///
/// The set stands twice in Swift, in files this bundle cannot compile
/// (APIClient.swift, PacketTunnelProvider.swift). Both are read from the
/// source, and so is that APIClient decides as `PinnedTrust` does.
///
/// The certificates are the files the CAs publish, and one that birdo.app
/// served on 2026-12-22 to a client that accepts only RSA. Every evaluation
/// names its trust anchor, is fixed in time and fetches nothing, so the tests
/// do not depend on the system's root store, today's date or the network.
///
/// The Let's Encrypt chains start at the issuing CA. The only public
/// certificate for birdo.app from there is a Certificate Transparency
/// precertificate, which no system accepts as a server's. No pin is on a
/// server's certificate, so the match is the same with one in front.
final class BirdoAppPinsTests: XCTestCase {

    private static let hosts = ["birdo.app", "api.birdo.app"]
    /// Inside the validity of every certificate below, ISRG Root YE's two
    /// copies and E7 (until 2027-03-12) included.
    private static let verifyDate = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15

    /// What the set gained in MR-3253: the start of each pin's label in
    /// third_party/cert-pins.json. No pin is written down here, because
    /// scripts/check-cert-pins.sh refuses a copy that it does not compare.
    private static let gained = ["GTS Root R1 - ", "WR1 - ", "Let's Encrypt YE1 - ", "Let's Encrypt YE2 - ",
                                 "Let's Encrypt YE3 - ", "ISRG Root YE - "]

    // MARK: - The set

    func testBothCopiesHoldTheSharedFilesFourteenPins() throws {
        let shared = try sharedPins().map(\.hash)
        XCTAssertEqual(shared.count, 14)
        for path in [Self.app, Self.tunnel] {
            XCTAssertEqual(try pins(in: path).sorted(), shared.sorted(), path)
        }
    }

    func testEachNewPinIsTheKeyOfTheCertificateItIsNamedAfter() throws {
        let certificates = [Self.gtsRootR1, Self.wr1, Self.ye1, Self.ye2, Self.ye3, Self.rootYE]
        for (label, der) in Array(zip(Self.gained, certificates)) + [("ISRG Root YE - ", Self.rootYEByX2)] {
            let hash = try XCTUnwrap(PinnedTrust.spkiHash(of: certificate(der)), label)
            XCTAssertEqual(hash, try pin(label), label)
            XCTAssertTrue(try shipped().contains(hash), label)
        }
        XCTAssertEqual(Self.gained.count, certificates.count)
        XCTAssertEqual(try before().count, 8, "the set before MR-3253")
    }

    // MARK: - The chains

    /// The whole decision, server certificate and host name included.
    func testTheChainServedToRSAOnlyClientsIsTrustedOnlyWithTheNewPins() throws {
        for host in Self.hosts {
            XCTAssertTrue(PinnedTrust.isTrusted(try servedToRSA(), host: host, pins: try shipped()), host)
            XCTAssertFalse(PinnedTrust.isTrusted(try servedToRSA(), host: host, pins: try before()), "\(host), before")
        }
        XCTAssertFalse(PinnedTrust.isTrusted(try servedToRSA(), host: "example.com", pins: try shipped()), "another host")
    }

    /// A backup certificate's chain, whichever root the device trusts: ISRG
    /// Root X2, which is not pinned, or ISRG Root YE itself.
    func testALetsEncryptBackupChainMatchesOnlyWithTheNewPins() throws {
        for (name, issuer) in [("YE1", Self.ye1), ("YE2", Self.ye2), ("YE3", Self.ye3)] {
            for (sent, anchor, length) in [([issuer, Self.rootYEByX2], Self.isrgRootX2, 3), ([issuer], Self.rootYE, 2)] {
                let chain = try verified(sent, anchor: anchor)
                XCTAssertEqual(chain.count, length, name)
                XCTAssertTrue(matches(chain, try shipped()), name)
                XCTAssertFalse(matches(chain, try before()), "\(name), before")
            }
        }
    }

    /// E7, E8 and E9 have no pins of their own. In the copies that ISRG Root X1
    /// signed (valid until 2027-03-12) the chain ends at X1, which was pinned
    /// before and still is. That says nothing about their other copies.
    func testAChainThatEndsAtISRGRootX1MatchesWithTheOldPinsToo() throws {
        let chain = try verified([Self.e7], anchor: Self.isrgRootX1)
        XCTAssertEqual(chain.count, 2)
        XCTAssertTrue(matches(chain, try shipped()))
        XCTAssertTrue(matches(chain, try before()))
        XCTAssertFalse(matches(chain, try shipped().subtracting([pin("ISRG Root X1 - ")])), "without the root's pin")
        XCTAssertFalse(matches([chain[0]], try shipped()), "the match is on the root, not on E7")
    }

    // MARK: - The app's own check

    /// APIClient's delegate is a second copy of the decision: Apple's
    /// evaluation first, then the chain it returned, trust anchor included,
    /// then a match on any certificate, with the same key headers.
    func testTheAppsOwnCheckDecidesAsPinnedTrustDoes() throws {
        let app = try code(Self.app)
        let start = try XCTUnwrap(app.range(of: "final class PinningDelegate"))
        var rest = app[start.upperBound...]
        for step in ["guard SecTrustEvaluateWithError(trust, &trustError) else { completionHandler(.cancelAuthenticationChallenge, nil) return }",
                     "guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else { completionHandler(.cancelAuthenticationChallenge, nil) return }",
                     "for cert in chain {",
                     "if Self.pins.contains(hash) { completionHandler(.useCredential, URLCredential(trust: trust)) return } }",
                     "completionHandler(.cancelAuthenticationChallenge, nil)"] {
            let at = try XCTUnwrap(rest.range(of: step), "missing or out of order: \(step)")
            rest = rest[at.upperBound...]
        }
        XCTAssertEqual(app.components(separatedBy: ".useCredential").count - 1, 1, "one place accepts a server")
        XCTAssertEqual(try keyHeaders(in: Self.app), try keyHeaders(in: "iosApp/PacketTunnel/HeartbeatTrust.swift"))
    }

    // MARK: - Helpers

    private static let app = "iosApp/iosApp/Services/APIClient.swift"
    private static let tunnel = "iosApp/PacketTunnel/PacketTunnelProvider.swift"

    private struct PinFile: Decodable {
        struct Host: Decodable { let pins: [Pin] }
        struct Pin: Decodable { let hash: String; let label: String }
        let hosts: [String: Host]
    }

    private func sharedPins() throws -> [PinFile.Pin] {
        let file = try JSONDecoder().decode(PinFile.self, from: Data(contentsOf: root("third_party/cert-pins.json")))
        return try XCTUnwrap(file.hosts["birdo.app"]).pins
    }

    /// The pin of birdo.app whose label starts with `label`. Exactly one does.
    private func pin(_ label: String) throws -> String {
        let named = try sharedPins().filter { $0.label.hasPrefix(label) }
        XCTAssertEqual(named.count, 1, label)
        return try XCTUnwrap(named.first, label).hash
    }

    private func shipped() throws -> Set<String> { Set(try pins(in: Self.app)) }

    /// The set up to iPhone 1.4.40.
    private func before() throws -> Set<String> { try shipped().subtracting(Self.gained.map { try pin($0) }) }

    private func root(_ path: String) -> URL {
        // <repo>/iosApp/BirdoVPNTests/BirdoAppPinsTests.swift -> <repo>
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(path)
    }

    /// The file without its comments, every run of white space one space.
    private func code(_ path: String) throws -> String {
        SwiftSourceScan.code(try String(contentsOf: root(path), encoding: .utf8))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func between(_ start: String, _ end: String, in path: String) throws -> String {
        let text = try code(path)
        XCTAssertEqual(text.components(separatedBy: start).count - 1, 1, "\(path): \(start)")
        let from = try XCTUnwrap(text.range(of: start), path)
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), path)
        return String(text[from.upperBound..<to.lowerBound])
    }

    private func pins(in path: String) throws -> [String] {
        try between("private static let pins: Set<String> = [", "]", in: path)
            .components(separatedBy: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
            .filter { !$0.isEmpty }
    }

    private func keyHeaders(in path: String) throws -> String {
        try between("switch (type, size) {", "default:", in: path)
    }

    private func matches(_ chain: [SecCertificate], _ pins: Set<String>) -> Bool {
        chain.contains { certificate in
            guard let hash = PinnedTrust.spkiHash(of: certificate) else { return false }
            return pins.contains(hash)
        }
    }

    private func certificate(_ base64: String, line: UInt = #line) throws -> SecCertificate {
        let der = try XCTUnwrap(Data(base64Encoded: base64), "fixture is not base64", line: line)
        return try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData), "fixture is not a certificate", line: line)
    }

    private func makeTrust(_ sent: [String], anchor: String) throws -> SecTrust {
        let certificates = try sent.map { try certificate($0) }
        var made: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &made), errSecSuccess)
        let trust = try XCTUnwrap(made)
        let anchors = [try certificate(anchor)]
        XCTAssertEqual(SecTrustSetAnchorCertificates(trust, anchors as CFArray), errSecSuccess)
        XCTAssertEqual(SecTrustSetVerifyDate(trust, Self.verifyDate as CFDate), errSecSuccess)
        XCTAssertEqual(SecTrustSetNetworkFetchAllowed(trust, false), errSecSuccess)
        return trust
    }

    private func servedToRSA() throws -> SecTrust {
        try makeTrust([Self.servedLeaf, Self.wr1], anchor: Self.gtsRootR1)
    }

    /// The chain Apple's evaluation returns, trust anchor included: what both
    /// copies of the decision look for a pin in.
    private func verified(_ sent: [String], anchor: String) throws -> [SecCertificate] {
        let trust = try makeTrust(sent, anchor: anchor)
        var error: CFError?
        let valid = SecTrustEvaluateWithError(trust, &error)
        XCTAssertTrue(valid, "not valid: \(String(describing: error))")
        return try XCTUnwrap(SecTrustCopyCertificateChain(trust) as? [SecCertificate])
    }

    // MARK: - Fixtures (DER, base64; in brackets: the start of the file's SHA-256)

    /// CN=birdo.app and *.birdo.app, RSA 2048, issued by WR1, 2026-12-18 to
    /// 2027-03-18, as served on 2026-12-22 [fef37256caf93cd1]
    private static let servedLeaf = [
        "MIIFCTCCA/GgAwIBAgIRALSo2FM+QFPpE4di8qMGuBMwDQYJKoZIhvcNAQELBQAwOzELMAkGA1UEBhMCVVMxHjAcBgNVBAoTFUdvb2ds",
        "ZSBUcnVzdCBTZXJ2aWNlczEMMAoGA1UEAxMDV1IxMB4XDTI2MTIxODE3MDExNloXDTI3MDMxODE3NTg1NFowFDESMBAGA1UEAxMJYmly",
        "ZG8uYXBwMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA8TKffhhK836b97vO8nNaR1bmgnn2+fTRYtxvAoWOoccOlYkrh3jE",
        "9laBZny+uAM2VCWp/qZ0cu8cj2RUX0qDowaxAU72es1nEbwOewk9E7BmOFaSB3DVN90MdZOz5L5a5zDpIzCSdWVXZGn3CDYAOVG49eaF",
        "GihDS7h2qp0uCDuJfXToy8uojKKkFuSWXob8xJAiizFFBTpqTWE1f9S1yySEhGdUqHCZCXyUYn9L/GwEY0rHg7xcbF4dUaKj3R1gWEol",
        "PhfRfFEw2VabFs8VAogl5BM5mMocX6DAvaTaL+7YYG6z1CZXR+DFremq8wnR//J4A4fc987/o09FPAoPAQIDAQABo4ICLTCCAikwDgYD",
        "VR0PAQH/BAQDAgWgMBMGA1UdJQQMMAoGCCsGAQUFBwMBMAwGA1UdEwEB/wQCMAAwHQYDVR0OBBYEFAYpkMf5aDpggb88YDSWvtJ+/EP8",
        "MB8GA1UdIwQYMBaAFGZpSdTeKpyRA8+JDiS4DjADboguMDUGCCsGAQUFBwEBBCkwJzAlBggrBgEFBQcwAoYZaHR0cDovL2kucGtpLmdv",
        "b2cvd3IxLmNydDAhBgNVHREEGjAYggliaXJkby5hcHCCCyouYmlyZG8uYXBwMBMGA1UdIAQMMAowCAYGZ4EMAQIBMDYGA1UdHwQvMC0w",
        "K6ApoCeGJWh0dHA6Ly9jLnBraS5nb29nL3dyMS82NktlRHlCdDU1US5jcmwwggELBgorBgEEAdZ5AgQCBIH8BIH5APcAfgBZbmwzhpSy",
        "WXKiVsig6N2QSnboCD3ahzsBCDgoFDzuWQAAAaKKUL6JAAgAAAUASCRfjgQDAEcwRQIgAZmgQTk/KLjgE4g1Y2qmbQ7ecoZ1sgaEWNoz",
        "9HQBsggCIQDdgFk9KIlauLgmy1acNrKpyHlZ5xFR8UsXMr5NsPlsJQB1AExj3JjlnB2riPYeij3ero+rRKM3e1+blMP7oZz8wb4mAAAB",
        "oopQvpQAAAQDAEYwRAIgNV6atNClyfuaYMMtEV3dBnCIIvkssTRpDDkuzfMvlnICIFSJ5eMdqnw0JVNvxZtEg09VT4ZiWQJaZznJdKFB",
        "PZLoMA0GCSqGSIb3DQEBCwUAA4IBAQATImp84WmeQMhDzMj/fNYQnmT8NlXwkG16nCihJ6PaqZrBKzeXk0BUd29pC5NlyZXRcfvvz6jp",
        "Jf/JdfGH9ift+nb7eouA6qTikVTx2r5bIeu7Au4SOrhzV/D6uyo9ybxjblcp5eVlK/tDaMXv6gnTtZ2rSLiVuP6uN479GANrMtH4jH6W",
        "GkqorqpHP7kMFvtpAK1Ac6b9YDuvW8pS/PXPcyE4Lz/pGEKfWiGb3cLFV9N9LuSCAifkRRRBxkwEfX6sY21Zb2x9+Anr2gIM7cwswSuj",
        "GQgnf0u9B/53W60JfCYaoHpLjEJOnb4TltWclWBeMAUIlXt6NvEJioe+qQYP",
    ].joined()

    /// i.pki.goog/wr1.crt [b10b6f00e609509e]
    private static let wr1 = [
        "MIIFCzCCAvOgAwIBAgIQf9niwtIEigR0tieibQhopzANBgkqhkiG9w0BAQsFADBHMQswCQYDVQQGEwJVUzEiMCAGA1UEChMZR29vZ2xl",
        "IFRydXN0IFNlcnZpY2VzIExMQzEUMBIGA1UEAxMLR1RTIFJvb3QgUjEwHhcNMjMxMjEzMDkwMDAwWhcNMjkwMjIwMTQwMDAwWjA7MQsw",
        "CQYDVQQGEwJVUzEeMBwGA1UEChMVR29vZ2xlIFRydXN0IFNlcnZpY2VzMQwwCgYDVQQDEwNXUjEwggEiMA0GCSqGSIb3DQEBAQUAA4IB",
        "DwAwggEKAoIBAQDPbjYWircr7kaYAx1TcA937qNLoHK+jyMtwkfGj1yN+T3mGo7uMyINyRFIuLBizvRpDXICfd7VJg/DbpvPfg7XIM/G",
        "kDujggbaOp3/bFa/3OlhlEXkabxPD8kTwK1hRHIggdAPK55oamJqj4oiV3lpK+IkM352YyxdvFFpfiMHsf92gfHuuFi1azUV76HmSCg5",
        "lzHZBx+Vp56uz5i8no2KA+Gwl01Qb5NMSh/4233xkJkVf+OW7e4xgepyPVId3yVkpQtwqp7oqLlHyKdaECVgb0Lh1z/njwzwwoNGMyDm",
        "S3cEdqFop10VGO/YKHc1rQ6tRuRibuKq+MzvN34PJrMHAgMBAAGjgf4wgfswDgYDVR0PAQH/BAQDAgGGMB0GA1UdJQQWMBQGCCsGAQUF",
        "BwMBBggrBgEFBQcDAjASBgNVHRMBAf8ECDAGAQH/AgEAMB0GA1UdDgQWBBRmaUnU3iqckQPPiQ4kuA4wA26ILjAfBgNVHSMEGDAWgBTk",
        "rysmcRorSCeFL1JmLO/wiRNxPjA0BggrBgEFBQcBAQQoMCYwJAYIKwYBBQUHMAKGGGh0dHA6Ly9pLnBraS5nb29nL3IxLmNydDArBgNV",
        "HR8EJDAiMCCgHqAchhpodHRwOi8vYy5wa2kuZ29vZy9yL3IxLmNybDATBgNVHSAEDDAKMAgGBmeBDAECATANBgkqhkiG9w0BAQsFAAOC",
        "AgEATuazCBEgkWAn+VGQTQIY7rjBidUihJfm1t/mTjo7KQR+3iDx4o2L06oeF0Q3wpKYpQgI/TeMqUlYMWQmZbWPE0PX8pfsVAE5E5tV",
        "Ojh34bNAJwDPVnsZVJwzN3nw5BGQ7sxRspFzIcM/qbbTpNeXf9II4Wsk2+Tv6FSVFZUL3/0uHradbruDWjRQ4IZ7mYqKiEqk08dpOZ+T",
        "mBzwykEGy1/IXberb6Ap1SSnn2+RI7t6N/fqPCrwwFjp8kg1G6etRATGBaPYCx+GjJMFPX+k97Alvoj3/98SvqdegLPYEPjvxUclHpiK",
        "LD63NMmVarVQddIL6kOvTe5k0pnxRnR+mndGHIQc77TLbcZFeja56PynlSqmer578c7CBrPqo1BVmPyWUK+v6sGuzs7Mq7QQaxVs4710",
        "cI/MpPp1ovxMVt17ENKxLk34LpEKAKVmqwnzbHHRjhXNeCC984XDOwLEp0K4MzHl8ZOWJQAakCdVlFC+PyA3GP2JX/QLoqWNHGuN9c9v",
        "LObDhHVs/L+65De+OdnnjpFGI9xxtsNyRsyaHdFAf5z7ulOoXDXkHCCej/Ehs5docReNt16W2xbH/EBuirJrOzFE2rtALxksl1TdEjOf",
        "IKXOJfUqQeVI5+hA7V+n1+A/n7Npg0S+5ODytWh5XW54ccN1drJnMK54ttozh0c=",
    ].joined()

    /// i.pki.goog/r1.crt [d947432abde7b7fa]
    private static let gtsRootR1 = [
        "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",
    ].joined()

    /// ye1.i.lencr.org [a2372d06431e9716]
    private static let ye1 = [
        "MIICizCCAhGgAwIBAgIQXd1w3TH4AchcGGp6BLgK/jAKBggqhkjOPQQDAzAuMQswCQYDVQQGEwJVUzENMAsGA1UEChMESVNSRzEQMA4G",
        "A1UEAxMHUm9vdCBZRTAeFw0yNTA5MDMwMDAwMDBaFw0yODA5MDIyMzU5NTlaMDMxCzAJBgNVBAYTAlVTMRYwFAYDVQQKEw1MZXQncyBF",
        "bmNyeXB0MQwwCgYDVQQDEwNZRTEwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAQHZVB1/mimla2hfSurylScjPMZaOJXLz/NnAc2sylm8WDy",
        "hU9Ccp+zASQi5vSwGGJjSGklkD9fdPR8GpyDIOIjCEfrnbt/v+ZSEPLLEGbaM6EccDbN7p9xteIm2Avf+ryjge4wgeswDgYDVR0PAQH/",
        "BAQDAgGGMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBIGA1UdEwEB/wQIMAYBAf8CAQAwHQYDVR0OBBYEFLsgykcL/tflnPmPCSqjjDdFsbzY",
        "MB8GA1UdIwQYMBaAFKPIJlqOoUzQNWP8myPIOq5W809WMDIGCCsGAQUFBwEBBCYwJDAiBggrBgEFBQcwAoYWaHR0cDovL3llLmkubGVu",
        "Y3Iub3JnLzATBgNVHSAEDDAKMAgGBmeBDAECATAnBgNVHR8EIDAeMBygGqAYhhZodHRwOi8veWUuYy5sZW5jci5vcmcvMAoGCCqGSM49",
        "BAMDA2gAMGUCMQDgjUEahFT/h3DRakqiPZpLvPgfZwkt6K2EOMmh1nvEzl83eMLYcod4GCl3b0J1Nn0CMBNYmEQJb4CEG5WoOe7aRn/L",
        "VKu6saHmHEynI7ysIPd8zQsK1HdmhlHKlw9Z5GpGvA==",
    ].joined()

    /// ye2.i.lencr.org [97658de8c68dfa98]
    private static let ye2 = [
        "MIICjDCCAhGgAwIBAgIQTfOxXdbAeExQfNN7WObxFTAKBggqhkjOPQQDAzAuMQswCQYDVQQGEwJVUzENMAsGA1UEChMESVNSRzEQMA4G",
        "A1UEAxMHUm9vdCBZRTAeFw0yNTA5MDMwMDAwMDBaFw0yODA5MDIyMzU5NTlaMDMxCzAJBgNVBAYTAlVTMRYwFAYDVQQKEw1MZXQncyBF",
        "bmNyeXB0MQwwCgYDVQQDEwNZRTIwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAARxmrQzkdbEEL3MqXt3dJQttYc47axkdDTHud5TPqM2z5uS",
        "D5cmk0WrHlWXvnlvqBLqiB34kluxIbmMyAiq3/YD6e80/vV259K8XQIdjFXloYOa0mIU71f7HQ09PvYDlw+jge4wgeswDgYDVR0PAQH/",
        "BAQDAgGGMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBIGA1UdEwEB/wQIMAYBAf8CAQAwHQYDVR0OBBYEFLlZ8o7PIvCG0zdI/3YUGLqC2FWH",
        "MB8GA1UdIwQYMBaAFKPIJlqOoUzQNWP8myPIOq5W809WMDIGCCsGAQUFBwEBBCYwJDAiBggrBgEFBQcwAoYWaHR0cDovL3llLmkubGVu",
        "Y3Iub3JnLzATBgNVHSAEDDAKMAgGBmeBDAECATAnBgNVHR8EIDAeMBygGqAYhhZodHRwOi8veWUuYy5sZW5jci5vcmcvMAoGCCqGSM49",
        "BAMDA2kAMGYCMQDIcnw5dcZLN9ffynXnnkLD/itSJEycJPb3sRkzeqBowup7vOsAwaqoCnNn/jh9wycCMQCJM6CPlaOC4pQYYbJtVPYb",
        "DKrIb2EKk5NpOpE6/XttQYZV/3gilB9l+Cc/DOVwmyg=",
    ].joined()

    /// ye3.i.lencr.org [82bcfc482cc19f71]
    private static let ye3 = [
        "MIICizCCAhGgAwIBAgIQLTM7c3DEJq+3k6hXVBAwZzAKBggqhkjOPQQDAzAuMQswCQYDVQQGEwJVUzENMAsGA1UEChMESVNSRzEQMA4G",
        "A1UEAxMHUm9vdCBZRTAeFw0yNTA5MDMwMDAwMDBaFw0yODA5MDIyMzU5NTlaMDMxCzAJBgNVBAYTAlVTMRYwFAYDVQQKEw1MZXQncyBF",
        "bmNyeXB0MQwwCgYDVQQDEwNZRTMwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAS7HaCvDM9Y3aYPW+iH6uUTK2KFUYx0vye5xK1KNTWZUglo",
        "iW2budqzvCQaarmJTNujiV+ZrWrOpox+N4kTsiCec6yfw7VGmErLC5ZSq2X4d2vJc1g8VIU3fb7CuzJ/bDOjge4wgeswDgYDVR0PAQH/",
        "BAQDAgGGMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBIGA1UdEwEB/wQIMAYBAf8CAQAwHQYDVR0OBBYEFPaiftZeI2/d3UVGYR6CFXXN8eaO",
        "MB8GA1UdIwQYMBaAFKPIJlqOoUzQNWP8myPIOq5W809WMDIGCCsGAQUFBwEBBCYwJDAiBggrBgEFBQcwAoYWaHR0cDovL3llLmkubGVu",
        "Y3Iub3JnLzATBgNVHSAEDDAKMAgGBmeBDAECATAnBgNVHR8EIDAeMBygGqAYhhZodHRwOi8veWUuYy5sZW5jci5vcmcvMAoGCCqGSM49",
        "BAMDA2gAMGUCMHD5+4lU6i9k7inE4Opkebs+IFjYjlD9BNaPyQe9/hBSjOOTaF5UZzlNy64JID6VUwIxANr7lTvWWzlGU1PpCR7lfDVX",
        "tmGgr3dPHkigUXaTWbbLrx84pOAdd3FEGJM2Kf5etA==",
    ].joined()

    /// ISRG Root YE, self-signed: letsencrypt.org/certs/gen-y/root-ye.der [e14ffcad5b002573]
    private static let rootYE = [
        "MIIB2TCCAWCgAwIBAgIRAKQCa6LvbHwg1AR+XmWmk4AwCgYIKoZIzj0EAwMwLjELMAkGA1UEBhMCVVMxDTALBgNVBAoTBElTUkcxEDAO",
        "BgNVBAMTB1Jvb3QgWUUwHhcNMjUwOTAzMDAwMDAwWhcNNDUwOTAyMjM1OTU5WjAuMQswCQYDVQQGEwJVUzENMAsGA1UEChMESVNSRzEQ",
        "MA4GA1UEAxMHUm9vdCBZRTB2MBAGByqGSM49AgEGBSuBBAAiA2IABDwS/6vhrcVqcbBo+wgdI3fwn9x7DNJJOY/lTOti0vkwuRN87RhE",
        "hTH17E7XyFjWsPYhIPt/wzOqxTd2b+4ZJNy9ID04YywF9U5zasDVyGSNErVNtz8uSGh5izW87j77GaNCMEAwDgYDVR0PAQH/BAQDAgEG",
        "MA8GA1UdEwEB/wQFMAMBAf8wHQYDVR0OBBYEFKPIJlqOoUzQNWP8myPIOq5W809WMAoGCCqGSM49BAMDA2cAMGQCMHhMr8N9LdL1VQKs",
        "9BdV81r76eXRB6mtjuNjzk6/lBsPNToWLTDzGYgtQKO1jl63uAIwGV7monyF377c+MM1oqVNs17sgu7F9YKZwgLmVbeOMDbKAXHtKMDL",
        "biGllCcs8f47",
    ].joined()

    /// ISRG Root YE, signed by ISRG Root X2, the copy a server sends: ye.i.lencr.org [0fc0901cca2bae9e]
    private static let rootYEByX2 = [
        "MIICpjCCAiugAwIBAgIRAIchZfw0tuX7qK3Vs3BftTowCgYIKoZIzj0EAwMwTzELMAkGA1UEBhMCVVMxKTAnBgNVBAoTIEludGVybmV0",
        "IFNlY3VyaXR5IFJlc2VhcmNoIEdyb3VwMRUwEwYDVQQDEwxJU1JHIFJvb3QgWDIwHhcNMjYwNTEzMDAwMDAwWhcNMzIwOTAyMjM1OTU5",
        "WjAuMQswCQYDVQQGEwJVUzENMAsGA1UEChMESVNSRzEQMA4GA1UEAxMHUm9vdCBZRTB2MBAGByqGSM49AgEGBSuBBAAiA2IABDwS/6vh",
        "rcVqcbBo+wgdI3fwn9x7DNJJOY/lTOti0vkwuRN87RhEhTH17E7XyFjWsPYhIPt/wzOqxTd2b+4ZJNy9ID04YywF9U5zasDVyGSNErVN",
        "tz8uSGh5izW87j77GaOB6zCB6DAOBgNVHQ8BAf8EBAMCAQYwEwYDVR0lBAwwCgYIKwYBBQUHAwEwDwYDVR0TAQH/BAUwAwEB/zAdBgNV",
        "HQ4EFgQUo8gmWo6hTNA1Y/ybI8g6rlbzT1YwHwYDVR0jBBgwFoAUfEKWrt5LSDv6kviejM9ti6lyN5UwMgYIKwYBBQUHAQEEJjAkMCIG",
        "CCsGAQUFBzAChhZodHRwOi8veDIuaS5sZW5jci5vcmcvMBMGA1UdIAQMMAowCAYGZ4EMAQIBMCcGA1UdHwQgMB4wHKAaoBiGFmh0dHA6",
        "Ly94Mi5jLmxlbmNyLm9yZy8wCgYIKoZIzj0EAwMDaQAwZgIxAMU19WCtmxVND8UHBZRoma49Z7jPs64Dma0eTu1OChVbB/2J7GV3nvYK",
        "Ax54uk1G9QIxAO0miLVJu8PLNiXXXkiE/gsK3CTRTF/aeo4bMX42Zw40csRU6AC26hSW1/IWaas6dg==",
    ].joined()

    /// ISRG Root X2, not pinned: letsencrypt.org/certs/isrg-root-x2.der [69729b8e15a86efc]
    private static let isrgRootX2 = [
        "MIICGzCCAaGgAwIBAgIQQdKd0XLq7qeAwSxs6S+HUjAKBggqhkjOPQQDAzBPMQswCQYDVQQGEwJVUzEpMCcGA1UEChMgSW50ZXJuZXQg",
        "U2VjdXJpdHkgUmVzZWFyY2ggR3JvdXAxFTATBgNVBAMTDElTUkcgUm9vdCBYMjAeFw0yMDA5MDQwMDAwMDBaFw00MDA5MTcxNjAwMDBa",
        "ME8xCzAJBgNVBAYTAlVTMSkwJwYDVQQKEyBJbnRlcm5ldCBTZWN1cml0eSBSZXNlYXJjaCBHcm91cDEVMBMGA1UEAxMMSVNSRyBSb290",
        "IFgyMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEzZvVn4CDCuwJSvMWSj5cz3es3mcFDR0HttwW+1qLFNvicWDEukWVEYmO6gbf9yoWHKS5",
        "xcUy4APgHoIYOIvXRdgKam7mAHf7AlF9ItgKbppbd9/w+kHsOdx1ymgHDB/qo0IwQDAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0TAQH/BAUw",
        "AwEB/zAdBgNVHQ4EFgQUfEKWrt5LSDv6kviejM9ti6lyN5UwCgYIKoZIzj0EAwMDaAAwZQIwe3lORlCEwkSHRhtFcP9Ymd70/aTSVaYg",
        "LXTWNLxBo1BfASdWtL4ndQavEi51mI38AjEAi/V3bNTIZargCyzuFJ0nN6T5U6VR5CmD1/iQMVtCnwr1/q4AaOeMSQ+2b1tbFfLn",
    ].joined()

    /// Let's Encrypt E7, not pinned: e7.i.lencr.org [aeb1fd7410e83bc9]
    private static let e7 = [
        "MIIEVzCCAj+gAwIBAgIRAKp18eYrjwoiCWbTi7/UuqEwDQYJKoZIhvcNAQELBQAwTzELMAkGA1UEBhMCVVMxKTAnBgNVBAoTIEludGVy",
        "bmV0IFNlY3VyaXR5IFJlc2VhcmNoIEdyb3VwMRUwEwYDVQQDEwxJU1JHIFJvb3QgWDEwHhcNMjQwMzEzMDAwMDAwWhcNMjcwMzEyMjM1",
        "OTU5WjAyMQswCQYDVQQGEwJVUzEWMBQGA1UEChMNTGV0J3MgRW5jcnlwdDELMAkGA1UEAxMCRTcwdjAQBgcqhkjOPQIBBgUrgQQAIgNi",
        "AARB6ASTCFh/vjcwDMCgQer+VtqEkz7JANurZxLP+U9TCeioL6sp5Z8VRvRbYk4P1INBmbefQHJFHCxcSjKmwtvGBWpl/9ra8HW0QDsU",
        "aJW2qOJqceJ0ZVFT3hbUHifBM/2jgfgwgfUwDgYDVR0PAQH/BAQDAgGGMB0GA1UdJQQWMBQGCCsGAQUFBwMCBggrBgEFBQcDATASBgNV",
        "HRMBAf8ECDAGAQH/AgEAMB0GA1UdDgQWBBSuSJ7chx1EoG/aouVgdAR4wpwAgDAfBgNVHSMEGDAWgBR5tFnme7bl5AFzgAiIyBpY9umb",
        "bjAyBggrBgEFBQcBAQQmMCQwIgYIKwYBBQUHMAKGFmh0dHA6Ly94MS5pLmxlbmNyLm9yZy8wEwYDVR0gBAwwCjAIBgZngQwBAgEwJwYD",
        "VR0fBCAwHjAcoBqgGIYWaHR0cDovL3gxLmMubGVuY3Iub3JnLzANBgkqhkiG9w0BAQsFAAOCAgEAjx66fDdLk5ywFn3CzA1w1qfylHUD",
        "aEf0QZpXcJseddJGSfbUUOvbNR9N/QQ16K1lXl4VFyhmGXDT5Kdfcr0RvIIVrNxFh4lqHtRRCP6RBRstqbZ2zURgqakn/Xip0iaQL0Id",
        "fHBZr396FgknniRYFckKORPGyM3QKnd66gtMst8I5nkRQlAg/Jb+Gc3egIvuGKWboE1G89NTsN9LTDD3PLj0dUMrOIuqVjLB8pEC6yk9",
        "enrlrqjXQgkLEYhXzq7dLafv5Vkig6Gl0nuuqjqfp0Q1bi1oyVNAlXe6aUXw92CcghC9bNsKEO1+M52YY5+ofIXlS/SEQbvVYYBLZ5ye",
        "iglV6t3SM6H+vTG0aP9YHzLn/KVOHzGQfXDP7qM5tkf+7diZe7o2fw6O7IvN6fsQXEQQj8TJUXJxv2/uJhcuy/tSDgXwHM8Uk34WNbRT",
        "7zGTGkQRX0gsbjAea/jYAoWv0ZvQRwpqPe79D/i7Cep8qWnA+7AE/3B3S/3dEEYmc0lpe1366A/6GEgk3ktr9PEoQrLChs6Itu3wnNLB",
        "2euC8IKGLQFpGtOO/2/hiAKjyajaBP25w1jF0Wl8Bbqne3uZ2q1GyPFJYRmT7/OXpmOH/FVLtwS+8ng1cAmpCujPwteJZNcDG0sF2n/s",
        "c0+SQf49fdyUK0ty+VUwFj9tmWxyR/M=",
    ].joined()

    /// letsencrypt.org/certs/isrgrootx1.der [96bcec06264976f3]
    private static let isrgRootX1 = [
        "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",
    ].joined()
}
