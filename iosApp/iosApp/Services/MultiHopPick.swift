import Foundation

/// The Multi-Hop screen's Connect: which pairs it offers, and what happens to a VPN
/// that is already running.
///
/// The server is asked for the pair first, through the running VPN, and the pair is
/// swapped in on that session (`VpnViewModel.switchToMultiHop`). So the VPN and its
/// kill switch stay up until the pair carries data, and stay as they are when the
/// server refuses it. The VPN is stopped first only where the server cannot make the
/// change under a running VPN, or cannot be asked through it; a pair refused then
/// brings the route before it back.
///
/// `ServerPick` says through which VPN the server is asked, as for a tap on another
/// server: one that has answered, and one that is up without an answer while its
/// on-demand rule holds the traffic back. A stop would take that rule away before the
/// server has agreed to the pair.
///
/// Foundation-only, pinned by MultiHopPickTests.
enum MultiHopPick {
    /// Why a chosen pair is not offered. Our server refuses both (birdo-web
    /// `MultiHopService.connectMultiHop`), so the screen says it before it asks.
    enum Fault: Equatable, Sendable, CaseIterable {
        case sameServer
        case sameCountry

        var message: String {
            switch self {
            // Android copy, verbatim (spec-home-servers-consent §3.7).
            case .sameServer: return "Entry and exit must be different servers."
            case .sameCountry: return "Entry and exit must be in different countries."
            }
        }
    }

    /// nil for a pair the server can take. It alone judges a server whose country the
    /// list does not name.
    static func fault<S: RelayRetryCandidate>(entry: S, exit: S) -> Fault? {
        if entry.id == exit.id { return .sameServer }
        let country = entry.countryCode.uppercased()
        guard !country.isEmpty, country == exit.countryCode.uppercased() else { return nil }
        return .sameCountry
    }

    /// What follows the attempt to swap the pair in on the running session.
    enum Step: Equatable, Sendable {
        /// The pair carries the VPN, or the system is dialling it.
        case done
        /// The attempt has ended, and the VPN is not stopped for it. After a refusal
        /// it is the one that ran before.
        case leaveAsItIs
        /// The server cannot make this change under the running VPN, above all another
        /// exit behind the same entry: stop the VPN and dial the pair.
        case stopThenDial
    }

    /// - Parameters:
    ///   - event: how the attempt ended. nil when it could not begin: without the key
    ///     and the profile of the running VPN there is nothing to go back to.
    ///   - rule: the on-demand rule after it. A session that drops after the swap has
    ///     the pair's profile saved, and an armed rule dials that one
    ///     (`LiveRebuildFollowUp.handOffToOnDemandRedial`).
    static func step(after event: LiveRebuildEvent?, rule: OnDemandRuleReading) -> Step {
        guard let event else { return .stopThenDial }
        if event == .newPeerHandshaked { return .done }
        if event == .sessionDroppedWhileProbing, rule.countsAsArmed { return .done }
        return LiveRebuildPolicy.directive(for: event).stopsTheTunnel ? .stopThenDial : .leaveAsItIs
    }

    /// A pair picked over a running VPN, from the tap to the end.
    ///
    /// - Parameters:
    ///   - inPlace: the running VPN can carry the request (`ServerPick.inPlace`).
    ///   - swap: ask the server through the running VPN, and swap the pair in.
    ///   - rule: the on-demand rule, read after `swap`.
    ///   - isWanted: the user has not disconnected, signed out or dialled since.
    ///   - dial: stop the running VPN and dial the pair. Whether it took.
    ///   - goBack: dial the route the stopped VPN had.
    /// - Returns: whether the pair is up or on its way up.
    @MainActor
    static func run(inPlace: Bool,
                    swap: @MainActor () async -> LiveRebuildEvent?,
                    rule: @MainActor () -> OnDemandRuleReading,
                    isWanted: @MainActor () -> Bool,
                    dial: @MainActor () async -> Bool,
                    goBack: @MainActor () async -> Void) async -> Bool {
        if inPlace {
            let event = await swap()
            guard isWanted() else { return false }
            switch step(after: event, rule: rule()) {
            case .done: return true
            case .leaveAsItIs: return false
            case .stopThenDial: break
            }
        }
        if await dial() { return true }
        if isWanted() { await goBack() }
        return false
    }

    /// Whether the route before is dialled again. Only for a VPN that was stopped, and not
    /// beside another dial.
    ///
    /// - Parameter there: the VPN that is there now. One that is up, or that the system can
    ///   bring back by its rule, was not stopped, and a dial would take that rule away.
    static func mayGoBack(there: PairStart, isConnecting: Bool) -> Bool {
        there == .dial && !isConnecting
    }

    /// The words when the VPN was stopped for a pair that was then refused, and the app
    /// does not know the route it had. Some reasons, the server's own too, have no full stop.
    static func vpnIsOff(after why: String?) -> String {
        guard let why, let last = why.last else { return off }
        return why + (".!?".contains(last) ? " " : ". ") + off
    }

    private static let off = "The VPN is off now."

    /// What the screen says under a pair that did not take.
    ///
    /// - Parameters:
    ///   - wasStopped: the VPN was stopped for the pair.
    ///   - isThere: a VPN is up or on its way. The way back is not, once it has failed.
    static func words(after why: String, wasStopped: Bool, isThere: Bool) -> String {
        guard wasStopped, !isThere, !why.hasSuffix(off) else { return why }
        return vpnIsOff(after: why)
    }
}
