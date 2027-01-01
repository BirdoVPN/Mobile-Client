import Foundation

/// What the server's answer to a request for a new key means for a running VPN
/// that is being renewed (`HeartbeatRedial`): is it worth asking again, and
/// when.
///
/// Foundation-only, pinned by RedialPauseTests. The app's own errors become one
/// of these in VpnViewModel (`RedialAnswer.init(dialError:)`).
enum RedialAnswer: Equatable, Sendable {
    /// No answer came: the network, the request's cap, a certificate that did
    /// not fit.
    case noAnswer
    /// The server has decided. Asking again gets the same answer.
    case decided
    /// Not now. `notBefore`: the wait in seconds the server named, if any.
    case passes(notBefore: TimeInterval?)
    /// This server is full or out of use at the moment.
    case serverNotFree

    /// Whether the same request can get a key later.
    var isWorthAnotherRequest: Bool {
        switch self {
        case .passes, .serverNotFree: return true
        case .noAnswer, .decided: return false
        }
    }

    /// The same for a dial with the tunnel down, over the phone's own network: no
    /// answer there says nothing about the next try.
    var isWorthAnotherDial: Bool { self == .noAnswer || isWorthAnotherRequest }

    /// Whether the running VPN stays and the request is made again. Only behind
    /// the kill switch: without its block nothing would hold the traffic back
    /// while the VPN waits, so the answer ends the VPN and the user is told.
    func isPutOff(killSwitchInForce: Bool) -> Bool { killSwitchInForce && isWorthAnotherRequest }

    /// The length of the server's request limit in seconds: how long a 429 can
    /// last.
    static let requestLimitWindow: TimeInterval = 60

    /// An HTTP error.
    ///
    /// - Parameter inOwnWords: the body carried our server's own sentence.
    ///   Without one, something in front of the server has answered (a proxy, a
    ///   server that is just being replaced), and a 403 or a 404 of theirs says
    ///   nothing about this account.
    static func http(_ status: Int, inOwnWords: Bool) -> RedialAnswer {
        switch status {
        case 429:
            return .passes(notBefore: requestLimitWindow)
        case 408, 409, 425:
            return .passes(notBefore: nil)
        case 401, 426:
            return .decided
        case 400...499:
            return inOwnWords ? .decided : .passes(notBefore: nil)
        default:
            return .passes(notBefore: nil)
        }
    }

    /// A "no" inside a 200.
    static func refused(_ refusal: ConnectRefusedError) -> RedialAnswer {
        // The allowance counts whatever the reason says (`offersPlans`).
        if refusal.quotaExceeded { return .decided }
        switch refusal.reason {
        case .serverCapacity?, .serverUnavailable?:
            return .serverNotFree
        case .deviceLimit?, .plan?, .quotaExceeded?, .accountRestricted?, nil:
            return .decided
        }
    }
}

/// The wait between two requests for a new key while a running VPN is being
/// renewed in place. The tunnel, the on-demand rule and the kill switch's block
/// stay as they are for the whole wait.
///
/// The app asks after 5, 10, 20 and 40 seconds and then once a minute, and never
/// sooner than the server said. A server that is full or out of use is asked for
/// ten times; after that the app waits for the user to choose another one.
struct RedialPause: Equatable, Sendable {
    /// Seconds before the next request.
    static let steps: [TimeInterval] = [5, 10, 20, 40, 60]
    /// Up to this part is added at random, so that many phones do not ask in
    /// the same second.
    static let spread = 0.2
    /// How often one server that is full or out of use is asked for.
    static let requestsForOneServer = 10
    /// Milliseconds between two looks at what has changed.
    static let lookMs = 250

    /// The server the next request asks for; nil for a Multi-Hop pair.
    private var serverId: String?
    private var waits = 0
    private var timesNotFree = 0
    private var hasAskedOnceMore = false
    /// Between two requests. False while a request, or the tunnel's change to
    /// its key, is under way.
    private(set) var isWaiting = false
    /// False once the app has asked for the same server often enough.
    private(set) var asksByItself = true
    /// The next request goes out now, whatever is left of the wait.
    private(set) var isDue = false

    init(serverId: String? = nil) {
        self.serverId = serverId
    }

    /// `answer` has put the request off.
    ///
    /// - Parameter random: 0...1.
    /// - Returns: the seconds until the next request; nil when the app does not
    ///   ask again by itself.
    mutating func begin(after answer: RedialAnswer, random: Double) -> TimeInterval? {
        isWaiting = true
        isDue = false
        if answer == .serverNotFree { timesNotFree += 1 }
        asksByItself = timesNotFree < Self.requestsForOneServer
        guard asksByItself else { return nil }
        var seconds = Self.steps[min(waits, Self.steps.count - 1)]
        waits += 1
        if case .passes(let named?) = answer { seconds = max(seconds, named) }
        return seconds * (1 + Self.spread * min(max(random, 0), 1))
    }

    /// The user has chosen a server: ask for that one now, and count from the
    /// start.
    ///
    /// - Returns: false, and nothing changes, while a request is under way, and for
    ///   the server the app is about to ask for by itself. When the app has stopped
    ///   asking, a tap on that one counts too.
    mutating func retarget(to serverId: String) -> Bool {
        guard isWaiting, serverId != self.serverId || !asksByItself else { return false }
        self.serverId = serverId
        waits = 0
        timesNotFree = 0
        hasAskedOnceMore = false
        asksByItself = true
        isDue = true
        return true
    }

    /// The tunnel has stopped carrying data. A pause that would wait for the
    /// user asks once more: through a dead tunnel no answer comes, and that ends
    /// it. Once: an answer would mean that the tunnel is not dead.
    mutating func tunnelDied() {
        guard isWaiting, !asksByItself, !hasAskedOnceMore else { return }
        hasAskedOnceMore = true
        isDue = true
    }

    /// The next request goes out, or nobody waits for it any more.
    mutating func end() {
        isWaiting = false
        isDue = false
    }

    /// What the app says meanwhile. True whether the tunnel still carries data
    /// or not.
    ///
    /// - Parameter forPair: the VPN runs over a Multi-Hop pair. It takes no tap on
    ///   another server (`MultiHopSwitchRefusal`).
    func words(forPair: Bool) -> String {
        guard !asksByItself else { return RedialWords.renewing }
        return forPair ? RedialWords.chooseAnotherPair : RedialWords.chooseAnother
    }

    // MARK: - The wait

    /// What a look during the wait finds.
    enum Look: Equatable, Sendable {
        /// Nothing new.
        case nothing
        /// The tunnel is changing. No request now, however long it has been.
        case busy
        /// Ask now.
        case due
        /// Nobody waits for the key any more.
        case over
    }

    /// What a look finds, from the app as it is at that moment.
    ///
    /// - Parameters:
    ///   - isWanted: the user has not disconnected, signed out or dialled.
    ///   - isUp: the session is up.
    ///   - isReturning: the system is bringing its tunnel back.
    ///   - killSwitchInForce: there is a block to wait behind.
    func look(isWanted: Bool, isUp: Bool, isReturning: Bool, killSwitchInForce: Bool) -> Look {
        guard isWanted else { return .over }
        // The attempt itself finds nothing to work on, and says what follows.
        guard isUp else { return .due }
        if isReturning { return .busy }
        guard killSwitchInForce else { return .due }
        return isDue ? .due : .nothing
    }

    /// Waits `seconds`, or without an end when it is nil, and looks every
    /// `lookMs`. By the clock, not by the number of looks: iOS suspends an app
    /// that is not on screen, and the wait goes on meanwhile.
    ///
    /// - Returns: false when nobody waits for the key any more.
    @MainActor
    static func wait(for seconds: TimeInterval?,
                     now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
                     look: @MainActor () -> Look,
                     rest: @MainActor () async -> Void) async -> Bool {
        let start = now()
        while true {
            switch look() {
            case .over:
                return false
            case .due:
                return true
            case .busy:
                break
            case .nothing:
                if let seconds, start.duration(to: now()) >= .seconds(seconds) { return true }
            }
            await rest()
        }
    }
}

/// Whose turn it is to dial, while the app renews a connection whose tunnel it
/// had to stop. A waiting try dials only while this is still the app's last dial
/// and nobody has ended it.
struct RenewalTurn: Equatable, Sendable {
    /// The app's counter as the renewal began. A disconnect, a sign-out, a deleted
    /// account and a dial of the user's own move it, and that ends the renewal.
    let generation: Int
    /// The number of the renewal's last dial, or of the one that begins now.
    var dial: Int

    func isOn(in current: Int) -> Bool { generation == current }

    /// What a look finds while the renewal waits after its dial number `waited`.
    ///
    /// - Parameters:
    ///   - isDown: no session is up, and none is coming up.
    ///   - hasPick: the user has chosen another server since that dial.
    func look(after waited: Int, generation current: Int, isDown: Bool, hasPick: Bool) -> RedialPause.Look {
        guard isOn(in: current), dial == waited, isDown else { return .over }
        return hasPick ? .due : .nothing
    }
}

/// What the app says while it renews a connection by itself.
enum RedialWords {
    static let renewing = "Your VPN connection could not be renewed just now. Birdo keeps trying, "
        + "and the kill switch stays on. To go online without the VPN, tap Disconnect."
    static let chooseAnother = "This server isn't available right now, and Birdo has stopped trying it. "
        + "The kill switch stays on. Choose another server, or tap Disconnect to go online without the VPN."
    static let chooseAnotherPair = "A server on your Multi-Hop route isn't available right now, and Birdo has "
        + "stopped trying. The kill switch stays on. To use other servers, or to go online without the VPN, "
        + "tap Disconnect."
    /// The app had to stop the tunnel for it.
    static let vpnIsOff = "The VPN is off, and your traffic isn't protected. The connection could not be "
        + "renewed just now. Birdo keeps trying while the app is open."

    /// Whether `text` is one of these sentences, so that it goes away with what it is about.
    static func contains(_ text: String?) -> Bool {
        [renewing, chooseAnother, chooseAnotherPair, vpnIsOff].contains(text)
    }
}
