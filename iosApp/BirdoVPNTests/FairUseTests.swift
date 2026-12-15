import XCTest
import SwiftUI

/// MR-3029 (owner, 2026-11-13): the app never says "unlimited" without the
/// note: fair use, the number of devices, the blocked ports.
@MainActor
final class FairUseTests: XCTestCase {

    // MARK: - The words

    /// The website's words (`unlimitedQualifier`, birdo-web lib/plans.ts).
    func testTheNoteIsTheWebsitesSentence() {
        XCTAssertEqual(FairUse.sentence(devices: 3), "Fair use; up to 3 devices; some ports blocked (see Terms)")
        XCTAssertEqual(FairUse.sentence(devices: 5), "Fair use; up to 5 devices; some ports blocked (see Terms)")
        XCTAssertEqual(FairUse.sentence(devices: 1), "Fair use; up to 1 device; some ports blocked (see Terms)")
        XCTAssertEqual(FairUse.planFeature(devices: 3),
                       "Unlimited data (fair use; up to 3 devices; some ports blocked, see Terms)")
        XCTAssertEqual(FairUse.termsURL.absoluteString, "https://birdo.app/terms#2-description-of-service")
    }

    func testOnlyALineThatSaysSoPointsToTheTerms() {
        XCTAssertTrue(FairUse.pointsToTerms(FairUse.planFeature(devices: 5)))
        XCTAssertFalse(FairUse.pointsToTerms("All server locations"))
    }

    // MARK: - No "unlimited" without it

    /// A line that may say "unlimited" without the note in the same text.
    private struct Exception {
        let file: String
        /// The whole line, without its indentation.
        let line: String
        let reason: String
    }

    private let exceptions = [
        Exception(file: "FairUse.swift", line: "\"Unlimited data \\(clause(devices: devices))\"",
                  reason: "the note follows, from this file's own clause()"),
        Exception(file: "LimitView.swift",
                  line: "Text(hasCap ? \"\\(Self.wholeGb(limitGb)) GB / month\" : \"Unlimited\")",
                  reason: "the pill: the usage card right under it has the note"),
        Exception(file: "LimitView.swift", line: "Text(\"Unlimited data\")",
                  reason: "the card's title: FairUseNote is under it"),
        Exception(file: "LimitView.swift", line: "Text(\"Your plan has no monthly data cap.\")",
                  reason: "FairUseNote is the next line"),
        Exception(file: "ProfileView.swift", line: ": \"Unlimited data\")",
                  reason: "a chip: FairUseNote is under the chips"),
        Exception(file: "SubscriptionView.swift", line: ": \"Unlimited\")",
                  reason: "the current plan's Data: FairUseNote is under the numbers"),
    ]

    /// How a file is read: Swift has names and comments beside its texts,
    /// every line of a data file counts, and a picture has no text.
    private enum Reading {
        case swift, everyLine, picture
    }

    /// Nil for a kind of file nobody has decided on yet: the scan then fails.
    private func reading(_ name: String) -> Reading? {
        switch (name as NSString).pathExtension {
        case "swift": return .swift
        case "plist", "strings", "stringsdict", "xcstrings", "storekit", "json", "txt",
             "entitlements", "xcprivacy": return .everyLine
        case "png": return .picture
        default: return nil
        }
    }

    /// Every line of the file `name` that claims unlimited data.
    ///
    /// In Swift a line counts as text when it has a quote or is inside a
    /// multi-line string, so a name such as `unlimitedState` does not, and
    /// comment lines are skipped. In a data file every line counts: a plist's
    /// `<string>` has no quote.
    private func claims(in text: String, of name: String = "View.swift") -> [String] {
        guard let kind = reading(name), kind != .picture else { return [] }
        var found: [String] = []
        var multiline = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if kind == .swift {
                let wasInside = multiline
                if (line.components(separatedBy: "\"\"\"").count - 1) % 2 == 1 { multiline.toggle() }
                if line.hasPrefix("//") && !wasInside { continue }
                guard wasInside || line.contains("\"") else { continue }
            }
            if line.range(of: #"unlimited|\bno (monthly )?(data )?(cap|limit)\b|as much (data )?as you"#,
                          options: [.regularExpression, .caseInsensitive]) != nil {
                found.append(line)
            }
        }
        return found
    }

    private func carriesTheNote(_ line: String) -> Bool {
        line.contains("\\(FairUse.clause(devices: ") || [1, 3, 5].contains { line.contains(FairUse.clause(devices: $0)) }
    }

    func testTheScanSeesAClaimAndNotACommentOrAName() {
        XCTAssertEqual(claims(in: "    Text(\"Unlimited data\")"), ["Text(\"Unlimited data\")"])
        XCTAssertEqual(claims(in: "let a = \"UNLIMITED\""), ["let a = \"UNLIMITED\""])
        XCTAssertEqual(claims(in: "let a = \"\"\"\n// unlimited data\n\"\"\""), ["// unlimited data"])
        for text in ["There is no data cap", "No monthly limit", "Use as much as you like"] {
            XCTAssertEqual(claims(in: "Text(\"\(text)\")").count, 1, text)
        }
        XCTAssertEqual(claims(in: "// \"Unlimited\"\nprivate var unlimitedState: some View {"), [])
        XCTAssertFalse(carriesTheNote("Text(\"Unlimited data\")"))
        XCTAssertTrue(carriesTheNote("\"unlimited data \\(FairUse.clause(devices: 3)).\""))
        XCTAssertTrue(carriesTheNote("\"" + FairUse.planFeature(devices: 5) + "\""))
    }

    /// The first version of this scan read only lines with a quote, so a
    /// claim in a plist passed.
    func testTheScanReadsADataFileWithoutQuotesAndRefusesAnUnknownKind() {
        let plist = "  <key>NSFaceIDUsageDescription</key>\n  <string>Unlock unlimited data.</string>"
        XCTAssertEqual(claims(in: plist, of: "Info.plist"), ["<string>Unlock unlimited data.</string>"])
        XCTAssertEqual(claims(in: "Unlimited data", of: "Notes.txt"), ["Unlimited data"])
        XCTAssertEqual(claims(in: "// unlimited", of: "Localizable.strings"), ["// unlimited"])
        XCTAssertNil(reading("Offer.html"))
        XCTAssertNil(reading("Offer"))
    }

    /// The folders in iosApp/ that project.yml builds into the app and its
    /// extension.
    private func shippedFolders() throws -> Set<String> {
        var folders: Set<String> = []
        var ships = false
        var inSources = false
        let project = try String(contentsOf: iosRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        for line in project.components(separatedBy: .newlines)
        where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            let depth = line.prefix(while: { $0 == " " }).count
            if depth <= 2 && !line.isEmpty { ships = false }
            if depth <= 4 && !line.isEmpty { inSources = line == "    sources:" }
            if line == "    type: application" || line == "    type: app-extension" { ships = true }
            if ships && inSources && line.hasPrefix("      - path: ") {
                folders.insert(String(line.dropFirst(14).prefix(while: { $0 != "/" })))
            }
        }
        return folders
    }

    func testNothingVisibleSaysUnlimitedWithoutTheNote() throws {
        let root = iosRoot
        let folders = try shippedFolders()
        XCTAssertTrue(folders.isSuperset(of: ["iosApp", "PacketTunnel"]), "\(folders)")
        var files = [root.appendingPathComponent("BirdoVPN.storekit")]
        for folder in folders {
            let all = FileManager.default.enumerator(at: root.appendingPathComponent(folder),
                                                     includingPropertiesForKeys: [.isRegularFileKey],
                                                     options: .skipsHiddenFiles)?.compactMap { $0 as? URL } ?? []
            files += try all.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
        }
        XCTAssertGreaterThan(files.count, 100, "sources not found under \(root.path): this scan would be vacuous")

        var used = [Int](repeating: 0, count: exceptions.count)
        for file in files {
            let name = file.lastPathComponent
            guard let kind = reading(name) else {
                XCTFail("\(name): say in reading(_:) how this scan reads such a file")
                continue
            }
            if kind == .picture { continue }
            for line in claims(in: try String(contentsOf: file, encoding: .utf8), of: name) where !carriesTheNote(line) {
                if let at = exceptions.firstIndex(where: { $0.file == name && $0.line == line }) {
                    used[at] += 1
                } else {
                    XCTFail("\(name) claims unlimited data without the fair-use note (FairUse.swift): \(line)")
                }
            }
        }
        for (exception, count) in zip(exceptions, used) {
            XCTAssertEqual(count, 1, "\(exception.file): \(exception.line) (\(exception.reason))")
        }
    }

    /// The exceptions above lean on these.
    func testEachScreenDrawsTheNoteAndEachCardStatesItsOwnLimit() throws {
        let limit = try source("iosApp/Views/LimitView.swift")
        XCTAssertTrue(limit.contains("FairUseNote(devices: stats.maxConnections, alignment: .center)"))
        // The free plan's card names one plan, so it states that plan's limit.
        for offer in ["Upgrade to Operative for", "Operative includes"] {
            XCTAssertTrue(limit.contains("\"\(offer) unlimited data on every server \\(FairUse.clause(devices: 3)).\""), offer)
        }
        let profile = try source("iosApp/Views/ProfileView.swift")
        XCTAssertTrue(profile.contains("if subscription.bandwidthLimitGb <= 0 { FairUseNote(devices: subscription.maxConnections)"))
        let plans = try source("iosApp/Views/SubscriptionView.swift")
        XCTAssertTrue(plans.contains("if !sub.hasBandwidthCap { FairUseNote(devices: sub.maxConnections) }"))
        XCTAssertTrue(plans.contains("if FairUse.pointsToTerms(feature) { Link(destination: FairUse.termsURL) { line } }"))
        for devices in [3, 5] {
            XCTAssertTrue(plans.contains("\"\(devices) device connections\", \"All server locations\", "
                                         + "FairUse.planFeature(devices: \(devices)),"), "\(devices) devices")
        }
    }

    // MARK: - Large text

    /// At the largest text size, on the narrowest phone (320 pt, Display
    /// Zoom), no word of the new texts is wider than its line, so none breaks
    /// inside a word; and with no line limit, none is cut.
    func testNoWordOfTheNoteBreaksAtTheLargestSize() {
        let card: CGFloat = 320 - 2 * 20 - 2 * 16        // Limit tab
        let chips: CGFloat = 320 - 2 * 20 - 2 * 18       // Profile
        let feature: CGFloat = 320 - 2 * 16 - 2 * 20 - 24 // a plan card's line, less its checkmark
        for word in FairUse.sentence(devices: 5).split(separator: " ") {
            let width = laidOut(Text(String(word)).birdoFont(11).fixedSize(), width: nil).width
            XCTAssertLessThanOrEqual(width, min(card, chips), "\(word)")
        }
        for word in FairUse.planFeature(devices: 5).split(separator: " ") {
            let width = laidOut(Text(String(word)).font(BirdoTheme.Fonts.bodySmall).fixedSize(), width: nil).width
            XCTAssertLessThanOrEqual(width, feature, "\(word)")
        }
        let note = laidOut(FairUseNote(devices: 5), width: chips)
        let line = laidOut(Text("Fair").birdoFont(11).fixedSize(), width: nil)
        XCTAssertLessThanOrEqual(note.width, chips + 0.5)
        XCTAssertGreaterThan(note.height, line.height * 1.5, "the note did not wrap: is it cut?")
    }

    // MARK: - Helpers

    private final class Box {
        var size: CGSize?
    }

    private func laidOut<V: View>(_ view: V, width: CGFloat?) -> CGSize {
        let box = Box()
        let probe = view
            .background(GeometryReader { proxy -> Color in
                box.size = proxy.size
                return Color.clear
            })
            .frame(width: width)
            .environment(\.dynamicTypeSize, .accessibility5)
        _ = ImageRenderer(content: probe).cgImage
        guard let found = box.size else {
            XCTFail("not laid out")
            return .zero
        }
        return found
    }

    /// iosApp/, from this file's own path (iosApp/BirdoVPNTests/...).
    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The file's code lines, whitespace runs as one space.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
