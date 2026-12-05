import Foundation

/// The extension's 30 s beat around its exchange: how the liveness loop runs
/// it. Foundation-only, so BirdoVPNTests compiles this file directly and runs
/// it (HeartbeatBeatTests); PacketTunnelProvider, which calls it, cannot be
/// compiled into that bundle.

/// MR-2831 (vpn-88 LOW-3): the liveness loop's beat, launched and never
/// awaited, at most one at a time.
///
/// The beat goes THROUGH the tunnel (MR-953 F1), so on a dead tunnel, exactly
/// the one MR-1622's 10 s liveness check exists to catch, it runs to its 20 s
/// deadline. Awaited, it held the loop for those 20 s: the next sample came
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
