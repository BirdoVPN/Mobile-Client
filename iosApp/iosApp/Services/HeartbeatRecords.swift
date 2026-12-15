import Foundation

// MR-2524 review: the two heartbeat records the extension and the host share
// (the hand-off, `HeartbeatHandOff`, and the last good beat of a key,
// `HeartbeatLastOk`), over a seam. `TunnelBreakerStore` gives the real slots
// (shared keychain items, SecItem*); BirdoVPNTests gives slots in memory, so
// the records' round trip, the label-matched clear and the key match run in
// the un-hosted test bundle (HeartbeatRecordsTests), which cannot reach the
// keychain. The one-step write and the label compare themselves are the
// keychain's (TunnelBreakerStore), pinned by TunnelHeartbeatWiringTests.
//
// Foundation-only, compiled into the app, the extension and BirdoVPNTests.

/// One item per account, as the shared keychain holds them.
protocol HeartbeatSlots {
    func read(account: String) -> Data?
    /// One step: update the item in place, add it only when there is none, so
    /// no reader in either process finds the slot empty (review F4).
    func replace(account: String, data: Data, label: String)
    func delete(account: String)
    /// Delete the item only while it still carries `label`: the store itself
    /// compares, across both processes (review F4).
    func delete(account: String, label: String)
}

/// The heartbeat records on a set of slots.
struct HeartbeatRecords {
    static let handOffAccount = "heartbeat_handoff"
    static let lastOkAccount = "heartbeat_last_ok"

    let slots: any HeartbeatSlots

    /// The latest hand-off. Absent or unreadable (an unknown verdict name
    /// included) reads as nil: nothing handed over.
    var handOff: HeartbeatHandOff? {
        slots.read(account: Self.handOffAccount).flatMap { try? JSONDecoder().decode(HeartbeatHandOff.self, from: $0) }
    }

    /// Written in one step and labelled with the decision.
    func setHandOff(_ handOff: HeartbeatHandOff) {
        guard let data = try? JSONEncoder().encode(handOff) else { return }
        slots.replace(account: Self.handOffAccount, data: data, label: Self.label(of: handOff))
    }

    /// Delete `handOff` once the host has dealt with it, unless a newer one
    /// has been written since: that one is still owed.
    func clearHandOff(_ handOff: HeartbeatHandOff) {
        slots.delete(account: Self.handOffAccount, label: Self.label(of: handOff))
    }

    /// The last good beat of `keyId`; a record about another key reads as nil.
    func lastOk(for keyId: String) -> Date? {
        guard let data = slots.read(account: Self.lastOkAccount),
              let record = try? JSONDecoder().decode(HeartbeatLastOk.self, from: data),
              record.keyId == keyId else { return nil }
        return Date(timeIntervalSince1970: record.at)
    }

    func setLastOk(_ at: Date, keyId: String) {
        guard let data = try? JSONEncoder().encode(HeartbeatLastOk(keyId: keyId, at: at.timeIntervalSince1970)) else {
            return
        }
        slots.replace(account: Self.lastOkAccount, data: data, label: "last_ok")
    }

    /// Both records name the session's key: sign-out and deletion remove them
    /// (review F3).
    func clearAll() {
        slots.delete(account: Self.handOffAccount)
        slots.delete(account: Self.lastOkAccount)
    }

    /// One decision's label: its verdict and the instant it was made.
    static func label(of handOff: HeartbeatHandOff) -> String {
        "\(handOff.verdict.rawValue)@\(handOff.decidedAt)"
    }
}
