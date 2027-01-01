import XCTest

/// MR-2524 review F1 (2026-11-25): a host started COLD carries out a
/// heartbeat rebuild or move only on the route the dialling process kept
/// (`HeartbeatRoute`, `HeartbeatRouting` in HeartbeatRoute.swift), never on
/// QuickSelect's guess. Before, a cold host's move of a USER pick went to the
/// best server anywhere, and a Multi-Hop pair could be rebuilt as a single
/// hop. TunnelHeartbeatWiringTests pins where VpnViewModel keeps, restores
/// and consults it.
final class HeartbeatRouteTests: XCTestCase {

    private struct Node: RelayRetryCandidate {
        let id: String
        var name: String { id }
        var countryCode = "DE"
        var city = "Frankfurt"
        var load: Int32 = 10
        var isOnline = true
        var accessible = true
    }

    /// nl-1 is the best server anywhere; de-1b is de-1's same-city twin.
    private let list = [Node(id: "de-1"),
                        Node(id: "de-1b", load: 60),
                        Node(id: "de-2", city: "Berlin", load: 50),
                        Node(id: "nl-1", countryCode: "NL", city: "Amsterdam", load: 1)]

    private func carry(_ outcome: HeartbeatOutcome, _ route: HeartbeatRouteKnowledge) -> HeartbeatOutcome? {
        HeartbeatRouting.carry(outcome, knowing: route)
    }

    /// The table: a rebuild or a move waits for the route, or ends without
    /// one; a keep or an ending never depends on it.
    func testARebuildOrAMoveWaitsForTheRouteAndNeverGuessesIt() {
        let routes: [HeartbeatRouteKnowledge] = [.known, .pending, .unlisted(pair: false), .unlisted(pair: true), .unknown,
                                                 .unavailable]
        for route in routes {
            XCTAssertEqual(carry(.keep(nodeOffline: false, grace: nil), route), .keep(nodeOffline: false, grace: nil))
            XCTAssertEqual(carry(.end(.evicted), route), .end(.evicted))
            XCTAssertEqual(carry(.end(.quotaExceeded), route), .end(.quotaExceeded))
        }
        XCTAssertEqual(carry(.rebuild, .known), .rebuild)
        XCTAssertEqual(carry(.moveServer, .known), .moveServer)
        XCTAssertNil(carry(.rebuild, .pending), "a rebuild is dialled before the route is known")
        XCTAssertNil(carry(.moveServer, .pending), "a move is dialled before the route is known")
        XCTAssertEqual(carry(.rebuild, .unlisted(pair: false)), .end(.serverOffline))
        XCTAssertEqual(carry(.moveServer, .unlisted(pair: false)), .moveServer, "the move starts from the kept server")
        XCTAssertEqual(carry(.rebuild, .unlisted(pair: true)), .end(.multiHopRouteOffline))
        XCTAssertEqual(carry(.moveServer, .unlisted(pair: true)), .end(.multiHopRouteOffline))
        XCTAssertEqual(carry(.rebuild, .unknown), .end(.revoked), "nothing kept: never a guessed route")
        XCTAssertEqual(carry(.moveServer, .unknown), .end(.serverOffline), "nothing kept: never a guessed route")
    }

    /// The review's scenario: a USER picked de-1, iOS ended the app, the app
    /// started cold and the list loaded, then de-1 was drained. The kept route
    /// gives back the server AND the pick, so the move stays in Germany. The
    /// guess it replaces was the best server anywhere as an automatic pick.
    func testAColdHostMovesAUserPickOnlyWithinItsCountry() {
        let route = HeartbeatRoute(keyId: "key-a", serverId: "de-1", automatic: false,
                                   entryId: nil, exitId: nil, pairRoute: nil)
        XCTAssertFalse(route.isPair)
        guard case .single(let server) = route.match(in: list) else {
            return XCTFail("the dialled server is not found again")
        }
        XCTAssertEqual(server.id, "de-1")
        var drained = list
        drained[0].isOnline = false
        XCTAssertEqual(HeartbeatPolicy.moveTarget(from: server.id, in: drained, cached: drained,
                                                  origin: route.automatic ? .automatic : .user)?.server.id, "de-1b")
        XCTAssertEqual(QuickSelect.bestServer(in: drained)?.id, "nl-1", "the guess went abroad")
    }

    /// A DELETED server a cold host no longer finds in the list: the move
    /// starts from the kept id and pick. An automatic pick goes anywhere; a
    /// user pick, whose country nothing on this host knows any more, stops
    /// ("Choose another location"): never abroad.
    func testAColdHostNeverMovesAUserPickAbroadFromADeletedServer() {
        let route = HeartbeatRoute(keyId: "key-a", serverId: "de-1", automatic: false,
                                   entryId: nil, exitId: nil, pairRoute: nil)
        let deleted = Array(list.dropFirst())
        if case .unlisted = route.match(in: deleted) {} else { XCTFail("a deleted server is found") }
        XCTAssertNil(HeartbeatPolicy.moveTarget(from: "de-1", in: deleted, cached: deleted, origin: .user))
        XCTAssertEqual(HeartbeatPolicy.moveTarget(from: "de-1", in: deleted, cached: deleted,
                                                  origin: .automatic)?.server.id, "nl-1")
    }

    /// A pair comes back as the pair, so a rebuild keeps it and a drained node
    /// ends it. A node gone from the list ends it too: never a single hop.
    func testAColdHostKeepsAPairAPair() {
        let route = HeartbeatRoute(keyId: "key-a", serverId: nil, automatic: false,
                                   entryId: "de-1", exitId: "nl-1", pairRoute: "DE -> NL")
        XCTAssertTrue(route.isPair)
        guard case .pair(let entry, let exit) = route.match(in: list) else {
            return XCTFail("the pair is not found again")
        }
        XCTAssertEqual(entry.id, "de-1")
        XCTAssertEqual(exit.id, "nl-1")
        XCTAssertEqual(HeartbeatHandOff.Verdict.moveServer.hostOutcome(multiHop: true), .end(.multiHopRouteOffline))
        XCTAssertEqual(HeartbeatHandOff.Verdict.rebuild.hostOutcome(multiHop: true), .rebuild)
        if case .unlisted = route.match(in: [list[0], list[1]]) {} else { XCTFail("a pair without its exit is found") }
        XCTAssertEqual(carry(.rebuild, .unlisted(pair: true)), .end(.multiHopRouteOffline))
    }

    /// The kept route is server ids, the pick, the route label and the mark: nothing
    /// else, and it survives the round trip through UserDefaults' data.
    func testTheRouteIsKeptByIdsOnly() throws {
        let routes = [
            HeartbeatRoute(keyId: "key-a", serverId: "de-1", automatic: true, entryId: nil, exitId: nil, pairRoute: nil),
            HeartbeatRoute(keyId: "key-b", serverId: nil, automatic: false, entryId: "de-1", exitId: "nl-1",
                           pairRoute: "DE -> NL"),
        ]
        let allowed: Set<String> = ["keyId", "serverId", "automatic", "entryId", "exitId", "pairRoute", "namesItsServer"]
        for route in routes {
            let data = try JSONEncoder().encode(route)
            XCTAssertEqual(try JSONDecoder().decode(HeartbeatRoute.self, from: data), route)
            let keys = Set(((try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]).keys)
            XCTAssertTrue(keys.isSubset(of: allowed), "\(keys.subtracting(allowed))")
        }
    }

    // MARK: - The host's gate on a hand-off (HeartbeatHandOffGate)

    /// Admission: a hand-off about another session (or none) is deleted and
    /// never acted on; one about this session waits while it is not up or the
    /// host's own disconnect, switch or rebuild owns it, and is never dropped
    /// for that.
    func testAHandOffIsDroppedOnlyForAnotherSession() {
        typealias Gate = HeartbeatHandOffGate
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: "key-b", isConnected: true, busy: false), .drop)
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: nil, isConnected: true, busy: false), .drop)
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: nil, isConnected: false, busy: true), .drop)
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: "key-a", isConnected: false, busy: false), .wait,
                       "a cold start, before the status is seeded")
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: "key-a", isConnected: true, busy: true), .wait,
                       "the host's own rebuild or teardown owns the session")
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: "key-a", isConnected: false, busy: true), .wait)
        XCTAssertEqual(Gate.admit(handOffKeyId: "key-a", activeKeyId: "key-a", isConnected: true, busy: false), .proceed)
    }

    /// The step after the route: wait for the route; let the breaker's
    /// fail-open stop an ENDED session first (it then says the ending); carry
    /// out a rebuild or a move past a trip, clearing it.
    func testTheStepWaitsForTheRouteAndLetsTheFailOpenSayAnEnding() {
        typealias Gate = HeartbeatHandOffGate
        XCTAssertEqual(Gate.step(routed: nil, tripped: false), .wait)
        XCTAssertEqual(Gate.step(routed: nil, tripped: true), .wait)
        XCTAssertEqual(Gate.step(routed: .rebuild, tripped: false), .act(.rebuild, clearTrip: false))
        XCTAssertEqual(Gate.step(routed: .moveServer, tripped: false), .act(.moveServer, clearTrip: false))
        XCTAssertEqual(Gate.step(routed: .rebuild, tripped: true), .act(.rebuild, clearTrip: true))
        XCTAssertEqual(Gate.step(routed: .moveServer, tripped: true), .act(.moveServer, clearTrip: true))
        XCTAssertEqual(Gate.step(routed: .end(.evicted), tripped: false), .act(.end(.evicted), clearTrip: false),
                       "a lapsed trip: the live session is ended by the host")
        XCTAssertEqual(Gate.step(routed: .end(.evicted), tripped: true), .wait,
                       "the fail-open stops it first, then says the ending")
    }

    /// A cold host, end to end through the pure steps: the hand-off waits
    /// until the server list is loaded, then the kept route decides, and an
    /// unknown route ends rather than dial.
    func testAColdHostWaitsForTheListThenFollowsTheKeptRoute() {
        typealias Gate = HeartbeatHandOffGate
        let admitted = Gate.admit(handOffKeyId: "key-a", activeKeyId: "key-a", isConnected: true, busy: false)
        XCTAssertEqual(admitted, .proceed)
        let move = HeartbeatHandOff.Verdict.moveServer.hostOutcome(multiHop: false)
        XCTAssertEqual(Gate.step(routed: carry(move, .pending), tripped: false), .wait, "dialled before the list loaded")
        XCTAssertEqual(Gate.step(routed: carry(move, .known), tripped: false), .act(.moveServer, clearTrip: false))
        XCTAssertEqual(Gate.step(routed: carry(.rebuild, .unknown), tripped: false),
                       .act(.end(.revoked), clearTrip: false), "a guessed route was dialled")
        XCTAssertEqual(Gate.step(routed: carry(.rebuild, .unlisted(pair: true)), tripped: false),
                       .act(.end(.multiHopRouteOffline), clearTrip: false), "a pair became a single hop")
    }

    // MARK: - Review D1: a server list that cannot load

    /// A cold host waits for the server list only until its load fails or
    /// `listWait` (25 s) has passed. Through a dead tunnel the list never
    /// comes; waiting kept the device blocked until the extension's breaker
    /// tripped 3.5-7 min later. Then the rebuild or the move ends the session
    /// at once with the extension's own sentence, and still dials nothing.
    func testAListThatCannotLoadIsNotWaitedForLong() {
        let since = Date(timeIntervalSince1970: 1_793_000_000)
        XCTAssertEqual(HeartbeatRouting.listWait, 25)
        XCTAssertEqual(HeartbeatRouting.waitingForList(since: since, now: since, loadFailed: false), .pending)
        XCTAssertEqual(HeartbeatRouting.waitingForList(since: since, now: since.addingTimeInterval(24), loadFailed: false),
                       .pending)
        XCTAssertEqual(HeartbeatRouting.waitingForList(since: since, now: since.addingTimeInterval(25), loadFailed: false),
                       .unavailable, "a list that never comes is waited for past 25 s")
        XCTAssertEqual(HeartbeatRouting.waitingForList(since: since, now: since.addingTimeInterval(1), loadFailed: true),
                       .unavailable, "a failed load is waited for")
        XCTAssertEqual(carry(.rebuild, .unavailable), .end(.connectionLost))
        XCTAssertEqual(carry(.moveServer, .unavailable), .end(.connectionLost))
        XCTAssertEqual(HeartbeatEnding.connectionLost,
                       HeartbeatEnding(message: "The VPN connection stopped responding.", offersPlans: false))
        // Through the gate: the hand-off ends the session (no trip yet), or the
        // breaker's fail-open says it first (a trip already holds).
        XCTAssertEqual(HeartbeatHandOffGate.step(routed: carry(.rebuild, .unavailable), tripped: false),
                       .act(.end(.connectionLost), clearTrip: false))
        XCTAssertEqual(HeartbeatHandOffGate.step(routed: carry(.moveServer, .unavailable), tripped: true), .wait)
    }
}
