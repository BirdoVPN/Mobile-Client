import Foundation

/// MR-953 F1 — the parts of the heartbeat's through-tunnel exchange that need
/// no NetworkExtension: how long it may take, how it ends, and why it failed.
///
/// TunnelHeartbeatTransport drives a connection (NWConnection on iOS 18 /
/// macOS 15, NWTCPConnection below) and ends it through
/// `HeartbeatExchangeCompletion`, which resumes the caller exactly once. That
/// class and the deadline rule live here, Foundation-only, so BirdoVPNTests
/// compiles this file directly and runs them (HeartbeatExchangeTests): the
/// races between a response, the timeout and task cancellation are behaviour,
/// not something a source-text check can see.

/// Why a beat did not come back. `TunnelHeartbeatTransport.TransportError`
/// is this type under its old name.
///
/// Payload-free, and `CaseIterable` keeps it so: the provider logs a failed
/// beat by its case's name, `%{public}` (#710's review, LOW-1), so a case may never
/// carry a host, a URL or anything else.
enum HeartbeatTransportError: Error, Equatable, CaseIterable {
    /// No way into the tunnel right now. The beat was not sent anywhere.
    case tunnelUnavailable
    case invalidRequest
    case connectionFailed
    /// The certificate chain failed validation or matched no pin.
    case untrusted
    case timedOut
    case badResponse
    case cancelled
}

/// How long one exchange may take, connect to last byte.
enum HeartbeatExchangeTimeout {
    /// The longest any exchange may take: 20 s, the old URLSession's
    /// per-request timeout.
    static let cap: TimeInterval = 20

    /// How long after an exchange was stopped its connection and its owner
    /// are kept, at most, waiting for the connection to report its end
    /// (`HeartbeatConnectionSlot`).
    static let releaseAfterStop: TimeInterval = 5

    /// The request's own `timeoutInterval` when it asks for less than `cap`,
    /// otherwise `cap`.
    ///
    /// Review of #621: the transport always waited 20 s. A request that asks
    /// for less must get it: #605's dead-key probe asks for 5 s, because it
    /// runs while the tunnel may be holding every packet (`includeAllNetworks`).
    /// That probe stays outside the tunnel by the owner's decision (MR-2339,
    /// option (a)), so today only the beat comes through here; the rule keeps
    /// the probe's 5 s should it ever move in.
    /// URLRequest's default (60 s) leaves the 30 s beat at the cap. A value
    /// that is not a positive finite number is not a deadline: the cap again.
    static func seconds(for request: URLRequest, cap: TimeInterval = cap) -> TimeInterval {
        let asked = request.timeoutInterval
        guard asked.isFinite, asked > 0 else { return cap }
        return min(cap, asked)
    }
}

/// Resumes the caller exactly once, with whichever comes first: the response,
/// a failure, the timeout or task cancellation; then stops the connection.
final class HeartbeatExchangeCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HeartbeatHTTP.Response, Error>?
    private var finished = false
    private var stop: (@Sendable () -> Void)?

    /// The exchange has its outcome. A connection that has not started by now
    /// must not start.
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Where every exchange's deadline fires (MR-2830: #710's review, LOW-2).
    ///
    /// Not the exchange's own queue: that one also runs the iOS 18 verify
    /// block, whose `SecTrustEvaluateWithError` is synchronous and may block
    /// on the network, and every connection callback. A deadline queued
    /// behind them fired only once they let go, so a slow trust evaluation
    /// stretched the 20 s. Ending the exchange from here is safe: `finish`
    /// takes only this object's lock, and both exchanges' `stop` may be called
    /// from any thread (the timeout and task cancellation always could).
    static let deadlineQueue = DispatchQueue(label: "app.birdo.vpn.tunnel.heartbeat-deadline")

    /// Runs one exchange: `start` (on `queue`) opens the connection, which
    /// ends it with `finish`; `stop` closes it, once, whatever ended it. The
    /// deadline runs on `deadlineQueue`, never on `queue`.
    func run(timeout: TimeInterval, queue: DispatchQueue,
             start: @escaping @Sendable () -> Void,
             stop: @escaping @Sendable () -> Void) async throws -> HeartbeatHTTP.Response {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HeartbeatHTTP.Response, Error>) in
                lock.lock()
                if finished {
                    lock.unlock()
                    cont.resume(throwing: HeartbeatTransportError.cancelled)
                    return
                }
                continuation = cont
                self.stop = stop
                lock.unlock()
                Self.deadlineQueue.asyncAfter(deadline: .now() + timeout) { [self] in
                    finish(.failure(HeartbeatTransportError.timedOut))
                }
                // Review of #621: an exchange that ended before this block ran
                // (cancelled, or timed out behind a busy queue) was stopped
                // with nothing yet to stop. Starting it now would open a
                // connection that nothing ever cancels.
                queue.async { [self] in
                    guard !isFinished else { return }
                    start()
                }
            }
        } onCancel: {
            finish(.failure(HeartbeatTransportError.cancelled))
        }
    }

    /// The outcome. Only the first call counts; it stops the connection and
    /// resumes the caller.
    func finish(_ result: Result<HeartbeatHTTP.Response, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        let stop = self.stop
        continuation = nil
        self.stop = nil
        lock.unlock()
        stop?()
        cont?.resume(with: result)
    }
}

/// One exchange's connection, from the moment it is opened to its end
/// (review of #621).
///
/// The exchange is started on its queue and may be stopped from any thread
/// (the timeout, task cancellation, a failure in a callback). The rules:
///   - a slot that was stopped never opens: a connection made after the stop
///     is one that nothing would ever cancel;
///   - the connection is MADE outside the slot's lock (NetworkExtension may
///     call back into the exchange, and so into `stop`, while it makes it);
///     a stop that lands meanwhile finds nothing to cancel, so `open` cancels
///     what it made instead of handing it out;
///   - a stop after the open hands back the connection, to be cancelled;
///   - the owner (on the iOS 17 path the NWTCPConnection's authentication
///     delegate) is kept alive from the open until the connection reports its
///     end (`ended`), so no late delegate callback can reach a freed object;
///   - but never for ever: `releaseAfter` seconds after the stop the slot lets
///     go of the owner AND the connection whether or not the end was
///     reported. Otherwise a connection that never reports `.cancelled` would
///     keep one exchange, its connection and its buffer alive per beat. The
///     release happens once; an end reported later is harmless.
final class HeartbeatConnectionSlot<Connection: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let releaseAfter: TimeInterval
    private var stopped = false
    private var opening = false
    private var connection: Connection?
    private var owner: AnyObject?
    private var releaseScheduled = false

    /// - Parameters:
    ///   - queue: where the release fallback runs (the exchange's queue).
    ///   - releaseAfter: how long after the stop the owner is held at most.
    init(queue: DispatchQueue, releaseAfter: TimeInterval = HeartbeatExchangeTimeout.releaseAfterStop) {
        self.queue = queue
        self.releaseAfter = releaseAfter
    }

    /// Opens with `make`, called at most once and OUTSIDE the slot's lock,
    /// unless the slot was already stopped (or opened). Returns the connection
    /// it opened, nil otherwise; `owner` is held until the connection ends or
    /// the release fallback. A stop that landed while `make` ran gets the
    /// connection cancelled here, with `cancel`, and nil is returned.
    func open(retaining owner: AnyObject, _ make: () -> Connection?,
              cancel: (Connection) -> Void) -> Connection? {
        lock.lock()
        guard !stopped, !opening, connection == nil else {
            lock.unlock()
            return nil
        }
        opening = true
        lock.unlock()

        guard let made = make() else { return nil }

        lock.lock()
        connection = made
        self.owner = owner
        let stoppedMeanwhile = stopped
        lock.unlock()
        guard !stoppedMeanwhile else {
            cancel(made)
            scheduleRelease()
            return nil
        }
        return made
    }

    /// The connection, while the slot holds it.
    var current: Connection? {
        lock.lock()
        defer { lock.unlock() }
        return connection
    }

    /// No open from now on. Returns the connection to cancel, if one was
    /// opened, and starts the release fallback for it.
    func stop() -> Connection? {
        lock.lock()
        stopped = true
        let connection = self.connection
        lock.unlock()
        if connection != nil { scheduleRelease() }
        return connection
    }

    /// The connection reported its end: let go of the owner and the
    /// connection now. Harmless after the fallback, and twice.
    func ended() {
        release()
    }

    private func scheduleRelease() {
        lock.lock()
        guard !releaseScheduled, owner != nil else {
            lock.unlock()
            return
        }
        releaseScheduled = true
        lock.unlock()
        queue.asyncAfter(deadline: .now() + releaseAfter) { [self] in
            release()
        }
    }

    private func release() {
        lock.lock()
        let owner = self.owner
        let connection = self.connection
        self.owner = nil
        self.connection = nil
        lock.unlock()
        withExtendedLifetime((owner, connection)) {}   // the last releases happen outside the lock
    }
}

/// How an exchange ends when the server closes the connection.
enum HeartbeatExchangeOutcome {
    /// The server closed (the iOS 17 path's NWTCPConnection reported
    /// `.disconnected`). The request asks for `Connection: close`, so a close
    /// right after a complete answer is the normal end, and the state change
    /// can be reported before the read that saw the end: what has arrived is
    /// read as at EOF, and only an incomplete or unreadable answer fails.
    ///
    /// - Parameter failed: the connection ended on an error (MR-2833). That is
    ///   no end of the stream: only an answer complete by its own framing
    ///   counts, never a body that only the close could end.
    static func atClose(_ received: Data, failed: Bool = false) -> Result<HeartbeatHTTP.Response, Error> {
        if let response = try? HeartbeatHTTP.parse(received, atEOF: !failed) {
            return .success(response)
        }
        return .failure(HeartbeatTransportError.connectionFailed)
    }
}

/// What one read did to an exchange (MR-2833, from #710's review). Both
/// exchanges read with `ResponseReader.step` and do what it says.
enum HeartbeatReadStep: Equatable {
    /// The answer: stop reading.
    case answered(HeartbeatHTTP.Response)
    /// Read again.
    case readMore
    /// The exchange failed this way.
    case failed(HeartbeatTransportError)
}

extension HeartbeatHTTP.ResponseReader {
    /// Feeds one read: its bytes, if any; whether the server ended the stream
    /// cleanly (NWConnection's `isComplete`, an empty NWTCPConnection read);
    /// whether the read reported an error.
    ///
    /// Only a clean close is the end of the stream. The reads used to take an
    /// error as the end too, so a body that only the close could end (no
    /// Content-Length, not chunked) that an error cut short was read as
    /// complete. Now an error fails the exchange as `.connectionFailed`
    /// unless the answer is already complete by its own framing; an answer
    /// that cannot be read is `.badResponse`, as before.
    mutating func step(_ data: Data?, closed: Bool, failed: Bool) -> HeartbeatReadStep {
        if let data { append(data) }
        do {
            if let response = try response(atEOF: closed && !failed) { return .answered(response) }
        } catch {
            return .failed(.badResponse)
        }
        if failed { return .failed(.connectionFailed) }
        if closed { return .failed(.badResponse) }
        return .readMore
    }
}
