// TEMPORARY, never merged: what the Apple app's own TLS clients offer. run.sh says how; clients.swift holds the app's lines.
import Foundation
import Network
import Security

let host = "api.birdo.app"
let hybrid = 0x11EC  // X25519MLKEM768
let tls13 = 0x0304

struct Bad: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

func need(_ condition: Bool, _ text: String) throws { if !condition { throw Bad(text) } }

/// What one ClientHello offers, in its own order.
struct Hello {
    var server = ""
    var versions: [Int] = []
    var groups: [Int] = []
    var shares: [Int] = []
}

struct Reader {
    private var bytes: ArraySlice<UInt8>
    init(_ all: [UInt8]) { bytes = all[...] }
    var isEmpty: Bool { bytes.isEmpty }
    mutating func take(_ count: Int) throws -> [UInt8] {
        try need(bytes.count >= count, "the message is too short")
        let part = Array(bytes.prefix(count))
        bytes = bytes.dropFirst(count)
        return part
    }
    mutating func number(_ size: Int) throws -> Int { try take(size).reduce(0) { $0 * 256 + Int($1) } }
    /// A part that starts with its own length, written in `size` bytes.
    mutating func part(_ size: Int) throws -> Reader {
        let length = try number(size)
        return Reader(try take(length))
    }
    mutating func numbers() throws -> [Int] {
        var all: [Int] = []
        while !isEmpty { all.append(try number(2)) }
        return all
    }
}

/// The ClientHello message without its records (RFC 8446, 4.1.2).
func parse(_ message: [UInt8]) throws -> Hello {
    var whole = Reader(message)
    try need(try whole.number(1) == 1, "not a ClientHello")
    var body = try whole.part(3)
    _ = try body.take(2 + 32)  // the old version field and the random
    _ = try body.part(1)  // the session id
    _ = try body.part(2)  // the cipher suites
    _ = try body.part(1)  // the compression methods
    var extensions = try body.part(2)
    try need(body.isEmpty, "bytes after the extensions")
    var hello = Hello()
    while !extensions.isEmpty {
        let type = try extensions.number(2)
        var data = try extensions.part(2)
        switch type {
        case 0:
            var list = try data.part(2)
            _ = try list.number(1)
            let length = try list.number(2)
            hello.server = String(decoding: try list.take(length), as: UTF8.self)
        case 10:
            var list = try data.part(2)
            hello.groups = try list.numbers()
        case 43:
            var list = try data.part(1)
            hello.versions = try list.numbers()
        case 51:
            var list = try data.part(2)
            while !list.isEmpty {
                hello.shares.append(try list.number(2))
                _ = try list.part(2)
            }
        default: break
        }
    }
    return hello
}

func receive(_ socket: Int32, _ count: Int) throws -> [UInt8] {
    var all: [UInt8] = []
    while all.count < count {
        let missing = count - all.count
        var buffer = [UInt8](repeating: 0, count: missing)
        let got = recv(socket, &buffer, missing, 0)
        try need(got > 0, "the client closed before its ClientHello was complete")
        all += buffer.prefix(got)
    }
    return all
}

/// One ClientHello, put together from its records (RFC 8446, 5.1).
func readHello(_ socket: Int32) throws -> Hello {
    var message: [UInt8] = []
    while message.count < 4 || message.count < 4 + message[1...3].reduce(0, { $0 * 256 + Int($1) }) {
        let head = try receive(socket, 5)
        try need(head[0] == 22, "not a handshake record: type \(head[0])")
        message += try receive(socket, Int(head[3]) * 256 + Int(head[4]))
    }
    return try parse(message)
}

func loopback(_ port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    return address
}

/// Listens on 127.0.0.1, reads one ClientHello from every connection, answers nothing and closes.
final class Listener {
    let port: UInt16
    private let lock = NSLock()
    private var results: [Result<Hello, Error>] = []

    init() throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        var address = loopback(0)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listening, $0, size) == 0 && listen(listening, 8) == 0 && getsockname(listening, $0, &size) == 0
            }
        }
        try need(ready, "no listener")
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listening, nil, nil)
                if connection < 0 { return }
                var wait = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
                let result = Result { try readHello(connection) }
                lock.lock()
                results.append(result)
                lock.unlock()
                close(connection)
            }
        }
    }

    /// Everything heard so far. A connection is in it before it is closed, so a client that has ended is in it too.
    func heard() throws -> [Hello] {
        lock.lock()
        defer { lock.unlock() }
        return try results.map { try $0.get() }
    }
}

func isGrease(_ value: Int) -> Bool { value & 0x0F0F == 0x0A0A && value >> 8 == value & 0xFF }

func hex(_ value: Int) -> String { isGrease(value) ? "GREASE" : String(format: "0x%04X", value) }

func group(_ value: Int) -> String {
    if isGrease(value) { return "GREASE" }
    let names = [
        hybrid: "X25519MLKEM768", 0x11EB: "SecP256r1MLKEM768", 0x11ED: "SecP384r1MLKEM1024", 0x6399: "X25519Kyber768Draft00",
        0x001D: "X25519", 0x0017: "P-256", 0x0018: "P-384", 0x0019: "P-521",
    ]
    return (names[value] ?? "other") + " " + hex(value)
}

/// A real ClientHello of OpenSSL 3.5.4 (s_client -groups X25519MLKEM768:X25519:P-256 -servername api.birdo.app), read on
/// 127.0.0.1. The random, the session id and the key are zeros; "z20" stands for 20 zero bytes.
let sample: [UInt8] = (
    "16030105de010005da0303 z32 20 z33 3c130213031301c02cc030009fcca9cca8ccaac02bc02f009ec024c028006bc023c0270067c00a"
        + "c0140039c009c0130033009d009c003d003c0035002f01000555ff0100010000000012001000000d6170692e626972646f2e617070000b00"
        + "0403000102000a0008000611ec001d0017002300000016000000170000000d0036003409050906090404030503060308070808081a081b08"
        + "1c0809080a080b080408050806040105010601030303010302040205020602002b00050403040303002d00020101003304c604c411ec04c0"
        + " z1217 1b0003020001")
    .split(separator: " ").flatMap { piece -> [UInt8] in
        if piece.first == "z" { return [UInt8](repeating: 0, count: Int(piece.dropFirst())!) }
        let digits = Array(piece)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! }
    }

/// The control for the listener and the reader: OpenSSL's ClientHello as it is, in two records, and with the hybrid group taken out.
func controlOfTheListener() throws {
    func sent(_ bytes: [UInt8]) throws -> Hello {
        let listener = try Listener()
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        var address = loopback(listener.port)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        try need(connected && send(client, bytes, bytes.count, 0) == bytes.count, "the control could not send")
        var byte: UInt8 = 0
        _ = recv(client, &byte, 1, 0)  // until the listener closes
        let heard = try listener.heard()
        try need(heard.count == 1, "control: \(heard.count) ClientHellos instead of one")
        return heard[0]
    }
    let hello = try sent(sample)
    try need(hello.server == host && hello.versions == [tls13, 0x0303], "control: server or versions")
    try need(hello.groups == [hybrid, 0x001D, 0x0017] && hello.shares == [hybrid], "control: groups or key shares")

    func record(_ part: ArraySlice<UInt8>) -> [UInt8] { [22, 3, 1, UInt8(part.count >> 8), UInt8(part.count & 0xFF)] + part }
    let split = try sent(record(sample[5..<705]) + record(sample[705...]))
    try need(split.groups == hello.groups && split.shares == hello.shares, "control: two records")

    // The list of groups in the extension: 00 0a, its length 8, the list's length 6, then the hybrid group first.
    let list: [UInt8] = [0, 10, 0, 8, 0, 6, 0x11, 0xEC]
    let places = (0...sample.count - list.count).filter { Array(sample[$0..<$0 + list.count]) == list }
    try need(places.count == 1, "control: the list of groups is not there once")
    var without = Array(sample[..<places[0]]) + [0, 10, 0, 6, 0, 4] + Array(sample[(places[0] + list.count)...])
    func shorter(_ offset: Int, _ size: Int) {  // a length in front of the list
        let value = without[offset..<offset + size].reduce(0) { $0 * 256 + Int($1) } - 2
        for i in 0..<size { without[offset + i] = UInt8((value >> (8 * (size - 1 - i))) & 0xFF) }
    }
    shorter(3, 2)  // the record
    shorter(6, 3)  // the message
    let session = 5 + 4 + 2 + 32
    let suites = session + 1 + Int(sample[session])
    shorter(suites + 2 + Int(sample[suites]) * 256 + Int(sample[suites + 1]) + 2, 2)  // the extensions
    let less = try sent(without)
    try need(less.groups == [0x001D, 0x0017], "control: the group that was taken out is still seen")
    print("  control: the listener reads OpenSSL's groups \(hello.groups.map(group)), and \(less.groups.map(group)) with one taken out")
}

/// One request that must end in a broken handshake; everything the listener heard meanwhile.
func hellos(_ configuration: URLSessionConfiguration) throws -> [Hello] {
    let listener = try Listener()
    let done = DispatchSemaphore(value: 0)
    var end: Error?
    let session = URLSession(configuration: configuration)
    session.dataTask(with: URL(string: "https://\(host):\(listener.port)/")!) { _, _, error in
        end = error
        done.signal()
    }.resume()
    try need(done.wait(timeout: .now() + 90) == .success, "the request did not end")
    session.invalidateAndCancel()
    try need(end != nil, "the request should end with an error")
    return try listener.heard()
}

func hellos(_ parameters: NWParameters) throws -> [Hello] {
    let listener = try Listener()
    let done = DispatchSemaphore(value: 0)
    let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: listener.port)!, using: parameters)
    connection.stateUpdateHandler = { state in
        switch state {
        case .failed, .waiting, .ready: done.signal()
        default: break
        }
    }
    connection.start(queue: DispatchQueue(label: "heartbeat"))
    try need(done.wait(timeout: .now() + 90) == .success, "the connection did not end")
    connection.cancel()
    return try listener.heard()
}

#if os(macOS)
let system = "macOS"
#else
let system = "iOS"
#endif
let v = ProcessInfo.processInfo.operatingSystemVersion
let version = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion == 0 ? "" : ".\(v.patchVersion)")

func report(_ which: String, _ all: [Hello]) throws {
    // What makes it a measurement. Whether the hybrid group is there is the answer, and nothing here depends on it.
    try need(!all.isEmpty, "\(which): no ClientHello came")
    for (i, hello) in all.enumerated() {
        try need(hello.server == host, "\(which): the server name is \(hello.server)")
        try need(!hello.groups.isEmpty, "\(which): no groups")
        try need(Set(hello.shares).isSubset(of: hello.groups), "\(which): a key share for a group that is not offered")
        print("  \(which), ClientHello \(i + 1) of \(all.count): versions \(hello.versions.map(hex)), groups \(hello.groups.map(group)), key shares \(hello.shares.map(group))")
    }
    let first = all[0]
    try need(first.versions.contains(tls13), "\(which): the first ClientHello does not offer TLS 1.3")
    func yes(_ value: Bool) -> String { value ? "yes" : "no" }
    print("ANSWER os=\(system)-\(version) client=\(which) X25519MLKEM768 offered=\(yes(first.groups.contains(hybrid))) key-share=\(yes(first.shares.contains(hybrid)))")
}

setvbuf(stdout, nil, _IOLBF, 0)
do {
    try controlOfTheListener()
    let old = appConfiguration()
    old.tlsMaximumSupportedProtocolVersion = .TLSv12
    let held = try hellos(old)
    try need(!held.isEmpty && held.allSatisfy { !$0.groups.isEmpty && !$0.versions.contains(tls13) && $0.shares.isEmpty }, "control: TLS 1.2")
    print("  control: held to TLS 1.2, the app's client offers \(held[0].groups.map(group)) and no key share")
    try report("app", hellos(appConfiguration()))
    try report("extension", hellos(extensionConfiguration()))
    if #available(iOS 18.0, macOS 15.0, *) {
        try report("heartbeat", hellos(heartbeatParameters(host: host)))
    } else {
        print("  heartbeat: not measured, below iOS 18 the app uses NetworkExtension's own connection for it")
    }
} catch {
    print("NOT MEASURED on \(system) \(version): \(error)")
    exit(1)
}
