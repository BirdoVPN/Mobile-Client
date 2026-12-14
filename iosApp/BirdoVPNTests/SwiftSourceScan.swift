import Foundation

/// MR-2833 (from #710's review): what the source-text guards read.
///
/// `code` blanks comments the way the compiler sees them (line comments, block
/// comments, nested ones) and keeps string literals whole, so a `//` in a URL
/// no longer cuts its line out of a check and prose in a block comment no
/// longer satisfies one. `packetTunnelSources` lists every Swift file the
/// PacketTunnel target compiles, from project.yml, so a check over the target
/// cannot miss a file that was added to it. SwiftSourceScanTests runs both.
enum SwiftSourceScan {
    enum ScanError: Error, Equatable {
        case noTarget
        case noSources
        case missing(String)
    }

    /// `text` with every comment blanked: each of its scalars a space, its
    /// newlines kept, so every other scalar stays at its offset and line.
    /// Strings stay whole, raw (`#"..."#`) and multi-line ones and their
    /// interpolations included.
    static func code(_ text: String) -> String {
        var scanner = Scanner(Array(text.unicodeScalars))
        scanner.code(untilClosingParen: false)
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scanner.out)
        return String(out)
    }

    /// The Swift files project.yml's `PacketTunnel:` target compiles, relative
    /// to `iosRoot` (iosApp/), sorted: every `.swift` file under a directory
    /// source less its `excludes:`, and each listed `.swift` file. A target,
    /// a sources list or a listed path that is not there throws.
    static func packetTunnelSources(iosRoot: URL) throws -> [String] {
        let yml = try String(contentsOf: iosRoot.appendingPathComponent("project.yml"), encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n")
        let lines = yml.components(separatedBy: "\n")
        func indent(_ line: String) -> Int { line.prefix(while: { $0 == " " }).count }
        func isBlankOrComment(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.hasPrefix("#")
        }
        guard let target = lines.firstIndex(of: "  PacketTunnel:") else { throw ScanError.noTarget }
        var block: [String] = []
        for line in lines[(target + 1)...] {
            if !isBlankOrComment(line) && indent(line) <= 2 { break }
            block.append(line)
        }
        guard let sources = block.firstIndex(of: "    sources:") else { throw ScanError.noSources }
        var paths: [(path: String, excludes: [String])] = []
        var inExcludes = false
        for line in block[(sources + 1)...] where !isBlankOrComment(line) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            switch indent(line) {
            case ...4:
                break
            case 6 where trimmed.hasPrefix("- path: "):
                paths.append((String(trimmed.dropFirst("- path: ".count)), []))
                inExcludes = false
                continue
            case 8:
                inExcludes = trimmed == "excludes:"
                continue
            default:
                if inExcludes, trimmed.hasPrefix("- "), !paths.isEmpty {
                    let pattern = trimmed.dropFirst(2).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                    paths[paths.count - 1].excludes.append(pattern)
                }
                continue
            }
            break
        }
        guard !paths.isEmpty else { throw ScanError.noSources }

        let fm = FileManager.default
        var files: [String] = []
        for (path, excludes) in paths {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: iosRoot.appendingPathComponent(path).path, isDirectory: &isDirectory) else {
                throw ScanError.missing(path)
            }
            guard isDirectory.boolValue else {
                if path.hasSuffix(".swift") { files.append(path) }
                continue
            }
            let walk = fm.enumerator(atPath: iosRoot.appendingPathComponent(path).path)
            while let sub = walk?.nextObject() as? String {
                guard sub.hasSuffix(".swift"), !excludes.contains(where: { matches(sub, $0) }) else { continue }
                files.append("\(path)/\(sub)")
            }
        }
        return files.sorted()
    }

    /// An `excludes:` entry: a relative path, or `*` and a suffix.
    private static func matches(_ sub: String, _ pattern: String) -> Bool {
        pattern.hasPrefix("*") ? sub.hasSuffix(String(pattern.dropFirst())) : sub == pattern
    }

    private struct Scanner {
        let c: [Unicode.Scalar]
        var i = 0
        var out: [Unicode.Scalar] = []

        init(_ scalars: [Unicode.Scalar]) {
            c = scalars
            out.reserveCapacity(scalars.count)
        }

        func at(_ k: Int) -> Unicode.Scalar? { k < c.count ? c[k] : nil }

        mutating func keep(_ n: Int = 1) {
            for _ in 0..<n where i < c.count {
                out.append(c[i])
                i += 1
            }
        }

        mutating func blank(_ n: Int = 1) {
            for _ in 0..<n where i < c.count {
                out.append(c[i] == "\n" ? "\n" : " ")
                i += 1
            }
        }

        /// Code to the end of the text or, in an interpolation, through the
        /// parenthesis that closes it.
        mutating func code(untilClosingParen: Bool) {
            var depth = 0
            while i < c.count {
                let s = c[i]
                if s == "/" && at(i + 1) == "/" {
                    while i < c.count && c[i] != "\n" { blank() }
                } else if s == "/" && at(i + 1) == "*" {
                    blockComment()
                } else if s == "\"" || (s == "#" && rawStringStarts()) {
                    string()
                } else if untilClosingParen && s == "(" {
                    depth += 1
                    keep()
                } else if untilClosingParen && s == ")" {
                    keep()
                    if depth == 0 { return }
                    depth -= 1
                } else {
                    keep()
                }
            }
        }

        func rawStringStarts() -> Bool {
            var k = i
            while at(k) == "#" { k += 1 }
            return at(k) == "\""
        }

        /// From `/*` through the `*/` that closes it, nested ones included.
        mutating func blockComment() {
            var depth = 0
            repeat {
                if c[i] == "/" && at(i + 1) == "*" {
                    depth += 1
                    blank(2)
                } else if c[i] == "*" && at(i + 1) == "/" {
                    depth -= 1
                    blank(2)
                } else {
                    blank()
                }
            } while i < c.count && depth > 0
        }

        /// A string literal from its opening hashes or quote through its close.
        /// A single-line one that meets a newline first was no string: the
        /// scan goes back to code there.
        mutating func string() {
            var hashes = 0
            while at(i) == "#" {
                hashes += 1
                keep()
            }
            let multiLine = at(i + 1) == "\"" && at(i + 2) == "\""
            let quotes = multiLine ? 3 : 1
            keep(quotes)
            while i < c.count {
                let s = c[i]
                if s == "\\" && hashesFollow(i + 1, hashes) {
                    keep(1 + hashes)
                    if at(i) == "(" {
                        keep()
                        code(untilClosingParen: true)
                    } else {
                        keep()
                    }
                } else if s == "\"" && (!multiLine || (at(i + 1) == "\"" && at(i + 2) == "\""))
                            && hashesFollow(i + quotes, hashes) {
                    keep(quotes + hashes)
                    return
                } else if s == "\n" && !multiLine {
                    return
                } else {
                    keep()
                }
            }
        }

        func hashesFollow(_ k: Int, _ n: Int) -> Bool {
            (0..<n).allSatisfy { at(k + $0) == "#" }
        }
    }
}
