import Foundation

/// The extension's 30 s beat around its exchange: how the liveness loop runs
/// it. Foundation-only, so BirdoVPNTests compiles this file directly and runs
/// it (HeartbeatBeatTests); PacketTunnelProvider, which calls it, cannot be
/// compiled into that bundle.

/// MR-2831 (#710's review, LOW-3): the liveness loop's beat, launched and never
/// awaited, at most one at a time.
///
/// On a network that does not answer, a beat runs to its 20 s deadline, and on
/// a dead tunnel so does one that goes THROUGH the tunnel (MR-953 F1). Awaited,
/// it held MR-1622's 10 s liveness check for those 20 s: the next sample came
/// about 30 s later and the FAST rule could fire up to ~20 s late. The loop
/// now hands each beat to this slot and goes straight on:
///   - a beat still running when the next is due is NOT doubled: the new one
///     is skipped, so a dead tunnel never stacks 20 s exchanges;
///   - the beat ending frees the slot for the next one;
///   - `cancel()` cancels the beat in flight and refuses every later launch.
///     The loop calls it from its cancellation handler, so a stop or a new
///     start cancels the beat at once, and `actOnHeartbeat`'s
///     `Task.isCancelled` check still drops a reply that lands afterwards
///     (review F5).
final class HeartbeatSingleFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight: Task<Void, Never>?
    private var launches = 0
    private var cancelled = false

    init() {}

    /// A beat is running.
    var isBeating: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight != nil
    }

    /// Starts `beat` in a task of its own unless one is still running or the
    /// slot was cancelled. Returns at once either way: true when it started.
    @discardableResult
    func launch(_ beat: @escaping @Sendable () async -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, inFlight == nil else { return false }
        launches &+= 1
        let this = launches
        // Made and stored under the lock: a `cancel()` racing this launch
        // either finds the task or comes first and refuses it, and the task's
        // own `ended` waits for the lock, so it cannot clear the slot before
        // the slot holds it.
        inFlight = Task { [weak self] in
            await beat()
            self?.ended(this)
        }
        return true
    }

    /// Cancels the beat in flight, if any, and launches nothing from now on.
    func cancel() {
        lock.lock()
        cancelled = true
        let beat = inFlight
        inFlight = nil
        lock.unlock()
        beat?.cancel()
    }

    private func ended(_ launch: Int) {
        lock.lock()
        if launches == launch { inFlight = nil }
        lock.unlock()
    }
}

/// MR-2832 (#710's review, LOW-4): what one beat's result means.
///
/// Only a 2xx whose body decodes as the host's `HeartbeatResult` (the host's
/// decoder too, MR-2524) is judged by `actOnHeartbeat`. Everything else is
/// ignored, so a missed beat never ends a live tunnel: a transport failure,
/// a stale-token 401, a 5xx, a body that is not a reply. That rule used to
/// live inline in `PacketTunnelProvider.sendHeartbeat`, which BirdoVPNTests
/// cannot compile; here HeartbeatBeatTests runs it once per class.
enum HeartbeatBeatOutcome: Equatable, Sendable {
    /// A 2xx `HeartbeatResult`: the provider judges it.
    case judge(HeartbeatResult)
    /// No way into the tunnel (`.tunnelUnavailable`): the beat was sent
    /// nowhere, and never around the tunnel.
    case skipped
    /// The transport failed; ignored. `cause` is the `HeartbeatTransportError`
    /// case's name, or "unclassified" for any other error, never the error's
    /// own description (#710's review, LOW-1): the provider logs it `%{public}`.
    case transportFailed(cause: String)
    /// Not a 2xx (a stale-token 401, a 5xx); ignored whatever the body says.
    case ignoredStatus(Int)
    /// A 2xx whose body is not a `HeartbeatResult`, or an answer that is not
    /// HTTP; ignored (fail OPEN).
    case unreadable

    /// The outcome of one `TunnelHeartbeatTransport.send`.
    static func of(_ result: Result<(Data, URLResponse), Error>) -> HeartbeatBeatOutcome {
        switch result {
        case .failure(let error):
            if (error as? HeartbeatTransportError) == .tunnelUnavailable { return .skipped }
            return .transportFailed(cause: (error as? HeartbeatTransportError).map { String(describing: $0) } ?? "unclassified")
        case .success(let (data, response)):
            guard let http = response as? HTTPURLResponse else { return .unreadable }
            guard (200...299).contains(http.statusCode) else { return .ignoredStatus(http.statusCode) }
            guard let reply = try? JSONDecoder().decode(HeartbeatResult.self, from: data) else { return .unreadable }
            return .judge(reply)
        }
    }
}
