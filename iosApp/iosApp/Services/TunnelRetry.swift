import Foundation

/// What the extension does about a dead tunnel that nothing would dial again.
///
/// With an on-demand rule armed (the kill switch) the extension cancels a dead
/// tunnel and iOS dials it again. Without a rule the same cancel ENDS the VPN,
/// and 20 s of unanswered sends (`DeadTunnelDetector.fastDead`) were enough for
/// it. So without a rule the extension first asks the same server again, in
/// place, a few times with growing waits. The tunnel stays up meanwhile, so
/// nothing leaves around it. Only a server that stays silent through all of
/// them ends the VPN, and then the user is told (`TunnelEndNotice`).
///
/// Foundation-only: compiled into the extension and into BirdoVPNTests, where
/// TunnelRetryTests runs the loop with stand-ins for the adapter and the clock.
enum TunnelRetry {
    /// Seconds the server has to answer after each attempt. Two minutes
    /// together: longer than a restart of WireGuard or a short loss of the
    /// network, and the most that a user without the kill switch is held
    /// without the internet for it.
    static let waits: [TimeInterval] = [10, 20, 30, 60]
    /// How often an answer is looked for within a wait, so that a server that
    /// is back carries traffic again within seconds.
    static let checkEvery: TimeInterval = 5

    enum Outcome: Equatable, Sendable {
        /// The server completed a handshake: the tunnel works again.
        case answered
        /// No attempt was answered.
        case silent
        /// The adapter is paused (the device is offline) or gone. That is not
        /// the server's silence: nothing is decided.
        case paused
        /// The loop was cancelled: the tunnel was stopped, or took another
        /// peer. Whoever did that owns what happens next.
        case stopped
    }

    /// Ask again before the tunnel is cancelled?
    ///
    /// - Parameter onDemandArmed: iOS dials the tunnel again after a cancel.
    ///   Then nothing changes here.
    static func applies(onDemandArmed: Bool, answer: DeadTunnelProbe.Answer,
                        decision: DeadTunnelProbe.Decision) -> Bool {
        // The server has released this key, or its server is drained: asking it
        // again can never be answered, only the app can rebuild.
        guard !onDemandArmed, answer != .leftToHost else { return false }
        switch decision {
        case .redialOnly, .charge(.diedAfterHandshake):
            return true
        case .charge, .keepWatching, .done:
            // `.neverEstablished`: three minutes of WireGuard's own attempts
            // were never answered; two more of the same help nobody.
            return false
        }
    }

    /// Ask in place, and never cancel? While nobody knows whether iOS would dial
    /// the tunnel again (`OnDemandMark.unsure`), a cancel can be the end of the
    /// VPN and of its block. So a dead tunnel stays, also one that was never
    /// answered, and the server is asked as `TunnelPatience` says.
    static func neverCancels(mark: OnDemandMark, decision: DeadTunnelProbe.Decision) -> Bool {
        guard mark == .unsure else { return false }
        switch decision {
        case .redialOnly, .charge:
            return true
        case .keepWatching, .done:
            return false
        }
    }

    /// The attempts.
    ///
    /// - Parameters:
    ///   - redial: starts one; false when no adapter is running.
    ///   - answered: has the server completed a handshake since? nil when no
    ///     adapter is running.
    ///   - pause: waits; false when the loop was cancelled.
    static func run(waits: [TimeInterval] = TunnelRetry.waits,
                    redial: () async -> Bool,
                    answered: () async -> Bool?,
                    pause: (TimeInterval) async -> Bool) async -> Outcome {
        for wait in waits {
            guard await redial() else { return .paused }
            var waited: TimeInterval = 0
            while waited < wait {
                let step = min(checkEvery, wait - waited)
                guard await pause(step) else { return .stopped }
                waited += step
                guard let done = await answered() else { return .paused }
                if done { return .answered }
            }
        }
        return .silent
    }
}

/// How often one session may go through `TunnelRetry.run`. A server that
/// completes the handshake but carries no traffic is judged dead again right
/// away; without a limit the phone would stay behind that tunnel for good.
///
/// Only such a server uses the rounds up. A tunnel that carries data again has
/// them all back (`read`), so a train ride with many short dead zones does not
/// end the VPN.
struct TunnelRetryBudget: Equatable, Sendable {
    static let rounds = 3
    static let window: TimeInterval = 10 * 60
    /// Data that arrives this long after the server's answer proves the tunnel.
    /// The first seconds do not: some networks let a new connection through and
    /// drop it soon after.
    static let provenAfter: TimeInterval = 30

    private var started: [TimeInterval] = []
    /// When the server last answered a round, nil once data has proven it.
    private var answeredAt: TimeInterval?
    /// The received bytes of the first reading `provenAfter` later.
    private var receivedThen: Int64?
    /// The attempts that nobody waits for (`TunnelRetry.neverCancels`).
    private(set) var patience = TunnelPatience()

    init() {}

    /// - Parameter now: wall-clock seconds. Not the uptime: it stands still
    ///   while the device sleeps, and rounds that are hours apart would count
    ///   as one streak.
    mutating func admit(now: TimeInterval) -> Bool {
        started.removeAll { now - $0 > Self.window }
        guard started.count < Self.rounds else { return false }
        started.append(now)
        return true
    }

    /// How the round just admitted ended.
    mutating func ended(_ outcome: TunnelRetry.Outcome, now: TimeInterval) {
        switch outcome {
        case .answered:
            answeredAt = now
            receivedThen = nil
        case .paused:
            // The phone went offline: that says nothing about the server.
            if !started.isEmpty { started.removeLast() }
        case .silent, .stopped:
            break
        }
    }

    /// An attempt of `patience` was made. A later reading shows its answer.
    mutating func asked(now: TimeInterval) {
        patience.asked(now: now)
        answeredAt = nil
        receivedThen = nil
    }

    /// A reading of a live tunnel. All rounds are there again once bytes have
    /// arrived between two readings that both came `provenAfter` or more after
    /// the answer. An idle tunnel is read every 30 s only, so with one of them
    /// earlier the bytes could be those of the first seconds.
    mutating func read(received: Int64, now: TimeInterval) {
        // The first one after an attempt of `patience`: the server has answered.
        if patience.isAsking, answeredAt == nil { answeredAt = now }
        guard let answered = answeredAt, now - answered >= Self.provenAfter else { return }
        guard let earlier = receivedThen, received >= earlier else {
            // The first of the two, or WireGuard has started anew at zero.
            receivedThen = received
            return
        }
        guard received > earlier else { return }
        started = []
        answeredAt = nil
        receivedThen = nil
        patience = TunnelPatience()
    }
}

/// When a silent server is asked again while the tunnel is never cancelled
/// (`TunnelRetry.neverCancels`). There is no last attempt, so the pauses grow:
/// the rounds of `TunnelRetry.run` first, then one attempt a minute, and one
/// every five minutes once ten have passed since the first. A change of the
/// network is followed by an attempt at once.
///
/// Each attempt is made and left: the extension looks at the tunnel every 10 s,
/// and those looks find the answer. An answer alone changes nothing here, since
/// some servers shake hands and carry nothing. Data does, and then the pauses
/// begin anew (`TunnelRetryBudget.read`).
struct TunnelPatience: Equatable, Sendable {
    /// Seconds after each of the first attempts.
    static let rounds = Array(repeating: TunnelRetry.waits, count: TunnelRetryBudget.rounds).flatMap { $0 }
    static let later: TimeInterval = 60
    static let seldom: TimeInterval = 5 * 60
    static let seldomAfter: TimeInterval = 10 * 60

    /// The first and the last attempt, nil while none was needed.
    private var firstAt: TimeInterval?
    private var lastAt: TimeInterval?
    private var count = 0

    init() {}

    var isAsking: Bool { lastAt != nil }

    /// - Parameters:
    ///   - now: wall-clock seconds, as in `TunnelRetryBudget.admit`.
    ///   - pathStableFor: seconds since the network last changed, 0 when that is
    ///     not known.
    func isDue(now: TimeInterval, pathStableFor: TimeInterval) -> Bool {
        guard let firstAt, let lastAt else { return true }
        // The clock was set back: no pause can be measured with it.
        guard now >= lastAt else { return true }
        if pathStableFor > 0, now - pathStableFor > lastAt { return true }
        let pause: TimeInterval
        if count <= Self.rounds.count {
            pause = Self.rounds[count - 1]
        } else {
            pause = now - firstAt < Self.seldomAfter ? Self.later : Self.seldom
        }
        return now - lastAt >= pause
    }

    mutating func asked(now: TimeInterval) {
        firstAt = min(firstAt ?? now, now)
        lastAt = now
        count += 1
    }
}
