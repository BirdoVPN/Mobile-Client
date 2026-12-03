import XCTest

/// MR-2524 review: the round trip of the two heartbeat records the extension
/// and the host share (`HeartbeatRecords`, HeartbeatRecords.swift), on slots
/// in memory that behave as the keychain items do: one item per account, a
/// write that replaces in place, and a delete that can be told to match the
/// item's label. `TunnelBreakerStore` hands the same code its keychain items
/// (pinned by TunnelHeartbeatWiringTests); this bundle cannot reach those.
final class HeartbeatRecordsTests: XCTestCase {

    /// The keychain items as the seam sees them, with a log of the calls.
    private final class MemorySlots: HeartbeatSlots {
        private(set) var items: [String: (data: Data, label: String?)] = [:]
        private(set) var calls: [String] = []

        func read(account: String) -> Data? {
            items[account]?.data
        }

        func replace(account: String, data: Data, label: String) {
            calls.append("replace \(account)")
            items[account] = (data, label)
        }

        func delete(account: String) {
            calls.append("delete \(account)")
            items[account] = nil
        }

        func delete(account: String, label: String) {
            calls.append("delete \(account) if \(label)")
            if items[account]?.label == label { items[account] = nil }
        }

        func put(account: String, raw: String) {
            items[account] = (Data(raw.utf8), nil)
        }
    }

    private func handOff(_ verdict: HeartbeatHandOff.Verdict, at decidedAt: TimeInterval,
                         key: String = "key-a") -> HeartbeatHandOff {
        HeartbeatHandOff(keyId: key, verdict: verdict, decidedAt: decidedAt)
    }

    func testAHandOffRoundTripsInOneStep() {
        let slots = MemorySlots()
        let records = HeartbeatRecords(slots: slots)
        XCTAssertNil(records.handOff, "nothing handed over yet")
        let first = handOff(.rebuild, at: 1_793_000_000)
        records.setHandOff(first)
        XCTAssertEqual(records.handOff, first)
        let second = handOff(.evicted, at: 1_793_000_030)
        records.setHandOff(second)
        XCTAssertEqual(records.handOff, second, "the latest decision wins")
        XCTAssertEqual(slots.calls, ["replace heartbeat_handoff", "replace heartbeat_handoff"],
                       "a write deleted first: a reader could find the slot empty")
        XCTAssertEqual(slots.items[HeartbeatRecords.handOffAccount]?.label, "evicted@1793000030.0")
    }

    /// The host clears the hand-off it read; one the extension wrote since is
    /// still owed and survives the clear.
    func testTheHostsClearNeverDeletesANewerHandOff() {
        let slots = MemorySlots()
        let records = HeartbeatRecords(slots: slots)
        let read = handOff(.rebuild, at: 1_793_000_000)
        records.setHandOff(read)
        let newer = handOff(.moveServer, at: 1_793_000_030)
        records.setHandOff(newer)          // the extension, between the host's read and its clear
        records.clearHandOff(read)
        XCTAssertEqual(records.handOff, newer, "a newer hand-off was deleted")
        records.clearHandOff(newer)
        XCTAssertNil(records.handOff)
        // The same verdict decided later is another decision.
        records.setHandOff(read)
        records.clearHandOff(handOff(.rebuild, at: 1_793_000_001))
        XCTAssertEqual(records.handOff, read)
    }

    /// The last good beat is read for its own key only.
    func testTheLastGoodBeatIsReadForItsKeyOnly() {
        let slots = MemorySlots()
        let records = HeartbeatRecords(slots: slots)
        XCTAssertNil(records.lastOk(for: "key-a"))
        let at = Date(timeIntervalSince1970: 1_793_000_000)
        records.setLastOk(at, keyId: "key-a")
        XCTAssertEqual(records.lastOk(for: "key-a"), at)
        XCTAssertNil(records.lastOk(for: "key-b"), "another session's clock is used")
        records.setLastOk(at.addingTimeInterval(120), keyId: "key-b")
        XCTAssertNil(records.lastOk(for: "key-a"), "one record: the newer key's")
        XCTAssertEqual(records.lastOk(for: "key-b"), at.addingTimeInterval(120))
        XCTAssertEqual(slots.calls.filter { $0.hasPrefix("delete") }, [], "a write deleted first")
    }

    /// Sign-out and deletion remove both records (review F3).
    func testClearingRemovesBothRecords() {
        let slots = MemorySlots()
        let records = HeartbeatRecords(slots: slots)
        records.setHandOff(handOff(.rebuild, at: 1))
        records.setLastOk(Date(timeIntervalSince1970: 1), keyId: "key-a")
        records.clearAll()
        XCTAssertNil(records.handOff)
        XCTAssertNil(records.lastOk(for: "key-a"))
        XCTAssertTrue(slots.items.isEmpty)
    }

    /// Anything unreadable reads as nothing: a newer build's verdict name, or
    /// bytes that are not a record. Nothing is acted on, nothing crashes.
    func testAnUnreadableRecordReadsAsNothing() {
        let slots = MemorySlots()
        let records = HeartbeatRecords(slots: slots)
        slots.put(account: HeartbeatRecords.handOffAccount, raw: #"{"keyId":"key-a","verdict":"teleport","decidedAt":1}"#)
        XCTAssertNil(records.handOff)
        slots.put(account: HeartbeatRecords.handOffAccount, raw: "not json")
        XCTAssertNil(records.handOff)
        slots.put(account: HeartbeatRecords.lastOkAccount, raw: #"{"keyId":"key-a"}"#)
        XCTAssertNil(records.lastOk(for: "key-a"))
        XCTAssertEqual(HeartbeatRecords.handOffAccount, "heartbeat_handoff")
        XCTAssertEqual(HeartbeatRecords.lastOkAccount, "heartbeat_last_ok")
    }
}
