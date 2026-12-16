import XCTest

/// MR-2833 (from #710's review): the source-text guards read code, not prose,
/// and the PacketTunnel guards read every Swift file the target compiles.
///
/// TunnelRouteContractGuardTests dropped everything after the first `//` on a
/// line, so a URL in a string cut the rest of its line out of the checks, and a
/// block comment stayed in: prose in one could satisfy a check. And it read
/// two files by name, so a third file in the target could open a connection
/// outside the tunnel unseen.
final class SwiftSourceScanTests: XCTestCase {

    /// `text` with `comment` (its last occurrence) blanked, scalar for scalar.
    private func blanked(_ text: String, _ comment: String) -> String {
        guard let range = text.range(of: comment, options: .backwards) else { return text }
        return text.replacingCharacters(in: range, with: String(repeating: " ", count: comment.unicodeScalars.count))
    }

    func testCommentsAreBlankedAndEverythingElseStaysWhereItWas() {
        let src = "let a = 1 // trailing\n/* block\n   two */ let b = 2\n/* outer /* nested */ still */ let c = 3\nlet d = 4"
        let code = SwiftSourceScan.code(src)
        XCTAssertEqual(code.unicodeScalars.count, src.unicodeScalars.count, "offsets moved")
        XCTAssertEqual(code.components(separatedBy: "\n").count, src.components(separatedBy: "\n").count, "lines moved")
        for kept in ["let a = 1", "let b = 2", "let c = 3", "let d = 4"] {
            XCTAssertTrue(code.contains(kept), kept)
        }
        for prose in ["trailing", "block", "two", "outer", "nested", "still"] {
            XCTAssertFalse(code.contains(prose), prose)
        }
    }

    func testAStringIsKeptWithWhatLooksLikeACommentInside() {
        let url = #"let u = URL(string: "https://api.birdo.app/v1")!; let s = URLSession(configuration: .ephemeral)"#
        XCTAssertEqual(SwiftSourceScan.code(url), url, "a // inside a string is no comment")
        let block = #"let p = "/* not a comment */"; q()"#
        XCTAssertEqual(SwiftSourceScan.code(block), block)
        let escaped = #"let e = "a \" // b"; g() // gone"#
        XCTAssertEqual(SwiftSourceScan.code(escaped), blanked(escaped, "// gone"))
        let raw = ##"let r = #"a "quoted" \ // b"#; f() // gone"##
        XCTAssertEqual(SwiftSourceScan.code(raw), blanked(raw, "// gone"))
        let multi = "let m = \"\"\"\n  // not a comment \"quoted\"\n  \"\"\"\nlet x = 1 // c"
        XCTAssertEqual(SwiftSourceScan.code(multi), blanked(multi, "// c"))
        let interpolated = #"let i = "\(f("x // y")) /* z */"; h() /* gone */"#
        XCTAssertEqual(SwiftSourceScan.code(interpolated), blanked(interpolated, "/* gone */"))
    }

    func testAQuoteInACommentOpensNoString() {
        let src = "// it's \"unterminated\nlet a = 1\n/* \" */ let b = 2 // \"\nlet c = 3"
        let code = SwiftSourceScan.code(src)
        for kept in ["let a = 1", "let b = 2", "let c = 3"] {
            XCTAssertTrue(code.contains(kept), kept)
        }
        XCTAssertFalse(code.contains("unterminated"))
        XCTAssertFalse(code.contains("\""))
    }

    /// The real target: the files project.yml's `PacketTunnel:` target compiles.
    func testThePacketTunnelSourcesAreTheTargetsSwiftFiles() throws {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = try SwiftSourceScan.packetTunnelSources(iosRoot: iosRoot)
        for expected in ["PacketTunnel/PacketTunnelProvider.swift", "PacketTunnel/TunnelHeartbeatTransport.swift",
                         "PacketTunnel/HeartbeatBeat.swift", "iosApp/Services/HeartbeatWire.swift",
                         "iosApp/Services/DeadTunnelDetector.swift", "iosApp/Services/CredentialRedaction.swift"] {
            XCTAssertTrue(files.contains(expected), expected)
        }
        XCTAssertFalse(files.contains("iosApp/Services/CredentialRedactingModels.swift"), "a host-only file")
        XCTAssertTrue(files.allSatisfy { $0.hasSuffix(".swift") })
        XCTAssertEqual(Set(files).count, files.count)
        for file in files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: iosRoot.appendingPathComponent(file).path), file)
        }
    }

    /// Only the target's own block counts, a directory source is walked less
    /// its excludes, and a missing source fails rather than shrinking the scan.
    func testTheSourcesAreReadFromTheTargetsOwnBlock() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("swift-source-scan-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("PacketTunnel/Sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Shared"), withIntermediateDirectories: true)
        for file in ["PacketTunnel/A.swift", "PacketTunnel/Sub/B.swift", "PacketTunnel/Skip.swift", "PacketTunnel/Info.plist",
                     "Shared/C.swift", "Shared/D.swift"] {
            try Data("// fixture\n".utf8).write(to: root.appendingPathComponent(file))
        }
        let yml = """
        targets:
          Host:
            sources:
              - path: Shared/D.swift
          PacketTunnel:
            type: app-extension
            sources:
              - path: PacketTunnel
                excludes:
                  - Info.plist
                  - Skip.swift
              # a comment between items
              - path: Shared/C.swift
            settings:
              base:
                PRODUCT_NAME: X
          Other:
            sources:
              - path: Shared/D.swift
        """
        try Data(yml.utf8).write(to: root.appendingPathComponent("project.yml"))
        XCTAssertEqual(try SwiftSourceScan.packetTunnelSources(iosRoot: root),
                       ["PacketTunnel/A.swift", "PacketTunnel/Sub/B.swift", "Shared/C.swift"])

        try Data(yml.replacingOccurrences(of: "Shared/C.swift", with: "Shared/Gone.swift").utf8)
            .write(to: root.appendingPathComponent("project.yml"))
        XCTAssertThrowsError(try SwiftSourceScan.packetTunnelSources(iosRoot: root))
        try Data("targets:\n  Host:\n    sources:\n      - path: Shared\n".utf8).write(to: root.appendingPathComponent("project.yml"))
        XCTAssertThrowsError(try SwiftSourceScan.packetTunnelSources(iosRoot: root))
    }
}
