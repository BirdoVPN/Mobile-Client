import Foundation
import NetworkExtension
import Security

/// Wraps NETunnelProviderManager for starting/stopping the WireGuard VPN tunnel.
///
/// Security posture:
/// - The WireGuard private key & PSK are written to the **shared keychain
///   access group** (see `writeSharedSecret`) and the tunnel extension reads
///   them by ID. They never appear in
///   `NETunnelProviderProtocol.providerConfiguration` (which is stored in
///   plaintext in NEVPN system preferences).
/// - `includeAllNetworks = true` enables the iOS kill switch: traffic is
///   blocked when the tunnel is down, even on cellular. With it, APNs and
///   device-communication traffic are kept in the tunnel too (MR-1728,
///   `KillSwitchProfileFlags`); carrier services stay exempt on purpose.
/// - `enforceRoutes = true` always (MR-953 F2): the tunnel's routes beat any
///   local or DHCP-pushed route (TunnelVision), kill switch on or off.
/// - `excludeLocalNetworks` tracks the user's Local Network Sharing setting
///   (default OFF, matching Android): ON keeps AirPlay / printers reachable by
///   routing LAN traffic around the tunnel; OFF carries the LAN in the tunnel.
///   iOS honours it only next to `enforceRoutes` or `includeAllNetworks`.
/// - `disconnectOnSleep = false` keeps the tunnel up across screen-off so
///   background fetches stay protected.
final class VPNManager: @unchecked Sendable {
    static let shared = VPNManager()

    /// AUDIT-C1: fully-qualified keychain access group shared with the
    /// PacketTunnel extension. The entitlement grants
    /// `$(AppIdentifierPrefix)app.birdo.vpn`, and on a PHYSICAL device an
    /// explicit `kSecAttrAccessGroup` must name the team-prefixed group
    /// exactly — the bare `"app.birdo.vpn"` literal fails with
    /// errSecMissingEntitlement (-34018), so every real-device connect threw
    /// `keychainUnavailable`. The simulator does not enforce this, which is
    /// how the unprefixed value ever appeared to work.
    /// MUST stay in lockstep with `PacketTunnelProvider.sharedAccessGroup`
    /// on the extension side — the two targets do not share source files, so
    /// the constant is declared once per side (team id pinned in project.yml).
    static let sharedKeychainAccessGroup = "KPUFGR98A5.app.birdo.vpn"

    /// Keychain service the tunnel secrets live under. Same literal
    /// `KeychainService.sharedService` uses, so the auth layer's blanket
    /// shared-secret wipe on logout still covers these accounts.
    private static let sharedKeychainService = "app.birdo.vpn.shared"

    /// Shared-keychain account the extension's heartbeat bearer token lives
    /// under, passed to the extension BY REFERENCE (`hb-access-token-ref`).
    ///
    /// Audit 2026-09-29, D-13: the token itself used to ride
    /// `providerConfiguration`, which NetworkExtension stores in the system VPN
    /// preferences and which outlived sign-out and account deletion. It now
    /// lives next to the WireGuard keys, is deleted on disconnect and by
    /// `KeychainService.clear()` on sign-out, and the persisted profile holds
    /// only its name. MUST match `KeychainService.clearAllSharedSecrets`.
    static let heartbeatTokenAccount = "hb_access_token"

    /// Provider-configuration keys that identify the account or session. All
    /// are removed from the persisted profile on sign-out / deletion
    /// (`scrubHeartbeatCredentials`); `hb-access-token` is the pre-1.4.32 key
    /// that carried the token itself.
    private static let heartbeatProfileKeys = ["hb-access-token", "hb-access-token-ref", "hb-key-id"]

    /// Fired on every NEVPNStatus transition AND replayed with the settled
    /// status whenever a manager finishes loading (finding #4/#7). The `didSet`
    /// covers the race where `loadManager()`'s async completion assigns
    /// `manager` (and calls this) BEFORE `VpnViewModel.init` gets to set the
    /// callback: on assignment we immediately replay the already-loaded
    /// manager's current status so a relaunch under a live tunnel doesn't show
    /// "Not Connected" forever. `handleStatusChange` is idempotent for a
    /// repeated `.connected`, so the belt-and-braces double fire is safe.
    var onStatusChange: ((NEVPNStatus) -> Void)? {
        didSet {
            guard let mgr = manager, let cb = onStatusChange else { return }
            let status = mgr.connection.status
            DispatchQueue.main.async { cb(status) }
        }
    }

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    /// MR-975 review: `.NEVPNConfigurationChange`, for the kill-switch chip.
    private var configurationObserver: NSObjectProtocol?

    /// Somebody disconnected before the profile was loaded. `loadManager`
    /// carries it out: until then the rule that dials the VPN again stays on.
    private let stopLock = NSLock()
    private var stopWaits = false

    private func takeWaitingStop() -> Bool {
        stopLock.withLock {
            defer { stopWaits = false }
            return stopWaits
        }
    }

    /// The app's changes of the profile. A second try to save one is made only
    /// while it is the latest (`ProfileSave`).
    private let profileEdits = ProfileEdits()

    /// REAL kill-switch blocking state, read from the system profile — NOT the
    /// user preference. True only when the persisted on-demand rule is armed
    /// AND the protocol has includeAllNetworks: that combination is what
    /// actually blackholes traffic while the tunnel is down. The preference
    /// alone proves nothing — connect() saves with on-demand disabled,
    /// disconnect() disarms before stopping, and applyKillSwitchFlag() arms
    /// only while a session is live, so in the steady disconnected state
    /// nothing is blocked no matter what the Settings toggle reads.
    /// VpnViewModel snapshots this on every status transition. The rule must
    /// be a CONNECT rule (MR-975): an enabled on-demand set without one does
    /// not dial the tunnel back.
    var killSwitchArmed: Bool { killSwitchState?.isArmed ?? false }

    /// MR-975: the kill-switch flags as the system profile holds them, for the
    /// Home chip (`KillSwitchChip`). Nil when no VPN configuration is loaded.
    var killSwitchState: KillSwitchSystemState? {
        manager.map(Self.killSwitchState(of:))
    }

    private static func killSwitchState(of mgr: NETunnelProviderManager) -> KillSwitchSystemState {
        let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol
        return KillSwitchSystemState(
            configurationEnabled: mgr.isEnabled,
            onDemandEnabled: mgr.isOnDemandEnabled,
            hasConnectRule: mgr.onDemandRules?.contains { $0 is NEOnDemandRuleConnect } ?? false,
            includeAllNetworks: proto?.includeAllNetworks ?? false
        )
    }

    /// MR-975: called on the main queue with the kill-switch state read FRESH
    /// from the system (`refreshKillSwitchState`): after this app's own
    /// kill-switch save, on every tunnel status change and on every
    /// configuration change. A Settings toggle changes no tunnel status, so
    /// without this the Home chip would show the pre-toggle state until the
    /// next transition.
    var onKillSwitchStateChange: ((KillSwitchSystemState?) -> Void)?

    /// Read the kill-switch state from a FRESH copy of the system's
    /// configuration and report it (from a review). The in-memory `manager`
    /// only knows this app's own edits: turning the VPN or On Demand off in iOS
    /// Settings (whether the first also ends the second is not known) or
    /// choosing another VPN there never reaches it, and a failed save leaves it
    /// edited while the system kept the old values. The fresh copy is read and
    /// dropped — never assigned to `manager` — so a reload can never overwrite
    /// edits this app is about to save. Nil when the configuration is gone or
    /// cannot be read. The tunnel extension's mark is corrected from the same
    /// copy (`OnDemandMark`).
    func refreshKillSwitchState() {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            guard let self else { return }
            let state = error == nil ? managers?.first.map(Self.killSwitchState(of:)) : nil
            let store = TunnelBreakerStore.shared
            if let mark = OnDemandMark.correction(of: store.onDemandMark, by: state) {
                store.setOnDemandMark(mark)
            }
            DispatchQueue.main.async { [weak self] in self?.onKillSwitchStateChange?(state) }
        }
    }

    /// Why the tunnel last went down, straight from NetworkExtension.
    ///
    /// The packet-tunnel extension runs in its own process: when it fails to
    /// start, the host app sees only `.disconnected` and has no idea whether the
    /// config was rejected, the keychain read failed, or the provider crashed.
    /// iOS records the reason on the connection, so surfacing it turns "the VPN
    /// just loops" into an actual diagnosis.
    private(set) var lastDisconnectReason: String?

    init() {
        loadManager()
        // MR-975 review: the user can turn this VPN off, turn On Demand off or
        // choose another VPN in iOS Settings at any time; the system posts this
        // for each, and only a fresh read sees it.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshKillSwitchState()
        }
    }

    deinit {
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Public

    /// - Parameter standing: whether the dial is still wanted. Asked after each
    ///   wait: before anything is written, and before the start.
    /// - Throws: `CancellationError` when it is not; nothing was started then.
    func connect(config: VPNConnectionConfig,
                 standing: @escaping @MainActor @Sendable () -> DialStanding) async throws {
        // SEC: validate the server response BEFORE any keychain write or
        // VPN preferences mutation. A malformed response must never reach
        // the system VPN configuration store.
        try config.validate()

        // REQUESTED-VS-GRANTED PQ GUARD (parity with Android
        // BirdoVpnService requested-vs-granted guard + desktop
        // enforce_requested_protection). If the user enabled Quantum Protection
        // but the server response is NOT post-quantum (quantumEnabled != true —
        // a backend regression, partial fleet rollout, or a response stripped by
        // a MitM), refuse the connection rather than silently establishing a
        // classical tunnel while the UI still shows PQ enabled. The
        // decapsulation in `resolveEffectivePsk` only covers the
        // server-SAID-PQ-but-decapsulation-failed case; this covers the
        // server-SAID-NOT-PQ case that iOS previously let fall through to the
        // classical PSK.
        let userRequestedPQ = UserDefaults.standard.object(forKey: "quantum_protection") as? Bool ?? true
        if userRequestedPQ && config.quantumEnabled != true {
            BirdoPQManager.shared.recordDisabled()
            throw VPNManagerError.quantumHandshakeFailed(.serverNotPostQuantum)
        }

        // A stop that still waits was for the VPN before this dial.
        _ = takeWaitingStop()
        let mgr = try await ensureManager()
        // Ended while the manager was loaded: no key is written.
        guard await standing() == .wanted else { throw CancellationError() }

        // The PSK decision is shared with the in-place rebuild (`swapConfig`),
        // so the two paths can never drift — see `resolveEffectivePsk`.
        let effectivePsk = try resolveEffectivePsk(config)

        // Park secrets in the shared keychain — the extension reads them by
        // ID instead of receiving them through plaintext provider config.
        // Written directly against the fully-qualified access group (AUDIT-C1)
        // so a real device never trips the unprefixed-group entitlement check.
        guard writeSharedSecret(account: "wg_private_key", value: config.privateKey) else {
            throw VPNManagerError.keychainUnavailable
        }
        if let psk = effectivePsk, !psk.isEmpty {
            guard writeSharedSecret(account: "wg_preshared_key", value: psk) else {
                // SEC: if the PSK write fails the extension would read a
                // missing secret and the tunnel would fail silently. Wipe the
                // already-written private key so we don't leave half-state.
                deleteSharedSecret(account: "wg_private_key")
                throw VPNManagerError.keychainUnavailable
            }
        } else {
            deleteSharedSecret(account: "wg_preshared_key")
        }

        // Build a redacted WG config string (no PrivateKey / PresharedKey).
        let wgConfig = buildRedactedWireGuardConfig(config)

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = "app.birdo.vpn.tunnel"
        proto.serverAddress = config.serverAddress
        // CRITICAL (finding #2): the liveness heartbeat must run in the
        // extension (it outlives the app; the host app is suspended on lock).
        // Pass the connection handle + a FRESH access token so the extension
        // can POST /vpn/heartbeat/{keyId} on its own. The token is parked in
        // the SHARED keychain group next to the WireGuard keys and passed BY
        // REFERENCE (`hb-access-token-ref`); providerConfiguration is stored
        // in the system VPN preferences and outlived sign-out, so the token no
        // longer rides it (audit 2026-09-29, D-13). NEVER log it. A
        // short-lived/stale token failing heartbeat must NOT tear the tunnel
        // down; only an explicit {valid:false} does.
        var providerConfig: [String: Any] = [
            "wg-config": wgConfig,
            "wg-private-key-ref": "wg_private_key",
            "wg-preshared-key-ref": (effectivePsk?.isEmpty == false) ? "wg_preshared_key" : "",
            // LIVE-PORT53: the Endpoint carries the server's own port. Without
            // this the extension treats the profile as an older build's and
            // pins its Endpoint to the relays' port (WireGuardPort).
            WireGuardPort.endpointPortSourceKey: WireGuardPort.endpointPortFromServer,
        ]
        if let keyId = config.keyId, !keyId.isEmpty {
            providerConfig["hb-key-id"] = keyId
        }
        // MR-2524: the extension's heartbeat decides as this app does, and a
        // drained server ends a Multi-Hop session where it moves a single hop.
        providerConfig[TunnelHeartbeatPolicy.multiHopKey] = config.multiHop != nil ? "1" : "0"
        // The bearer token goes into the shared keychain; the profile only
        // names it (D-13). No token = no extension heartbeat, never a failed
        // connect.
        for (key, value) in parkHeartbeatToken() {
            providerConfig[key] = value
        }
        // Never fabricate a plausible version: a "1.0.0" fallback is exactly
        // the hardcoded value that defeated the iOS version floor once already
        // (adaptive-transport rollout). An impossible sentinel is filterable
        // server-side; a real-looking one corrupts version attribution.
        // MUST stay in lockstep with PacketTunnelProvider's fallback.
        providerConfig["hb-client-version"] = Self.heartbeatClientVersion()
        proto.providerConfiguration = providerConfig
        // SEC: kill switch — when ON, block all traffic while the tunnel is not
        // up. User-toggleable, default ON: read the raw stored value so a fresh
        // install (absent key) defaults true even before the settings view model
        // has registered its defaults.
        let killSwitch = UserDefaults.standard.object(forKey: "kill_switch") as? Bool ?? true
        // Local Network Sharing is a user setting (default OFF, matching
        // Android's `AppPreferences.localNetworkSharing`). `excludeLocalNetworks`
        // routes LAN traffic *around* the tunnel, so hard-coding it to `true`
        // exempted every user's whole local subnet from the VPN regardless of
        // what the toggle said.
        let localNetworkSharing = UserDefaults.standard.bool(forKey: "local_network_sharing")
        // MR-1728: includeAllNetworks / enforceRoutes AND the exemptions Apple
        // otherwise leaves outside the tunnel (APNs, device communication),
        // decided in one place. MR-953 F2: enforceRoutes is on whatever the
        // kill switch says, and excludeLocalNetworks (which iOS honours only
        // with enforceRoutes or includeAllNetworks) follows Local Network
        // Sharing — see KillSwitchProfileFlags.
        Self.applyKillSwitchFlags(.forProfile(killSwitch: killSwitch,
                                              localNetworkSharing: localNetworkSharing),
                                  to: proto)
        proto.disconnectOnSleep = false

        profileEdits.begin(rule: false)
        // On-demand: NEVER arm it before the tunnel is actually up (finding #5).
        // Arming persists a NEOnDemandRuleConnect that survives even if the
        // failure path below deletes the server-side peer — iOS would then
        // auto-dial a dead peer, report .connected without a handshake, and the
        // kill switch (includeAllNetworks) would blackhole every packet under a
        // "Protected" UI. So we always save with on-demand DISABLED here; the
        // rule is armed only once the connection reaches .connected, via
        // applyKillSwitchFlag() called from VpnViewModel's .connected handler.
        TunnelBreakerStore.shared.setOnDemandArmed(false)

        do {
            // A save that iOS refuses gets a second try on the system's own copy.
            // Everything this dial sets stands in `change`: it is set again
            // there, whatever that copy says.
            try await ProfileSave.run(
                change: {
                    mgr.protocolConfiguration = proto
                    mgr.isEnabled = true
                    mgr.localizedDescription = "BirdoVPN"
                    mgr.onDemandRules = nil
                    mgr.isOnDemandEnabled = false
                    try await Self.save(mgr)
                },
                reload: { try await self.reload(mgr) },
                helps: ProfileSave.canHelp,
                isWanted: { await standing() == .wanted })
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                mgr.loadFromPreferences { error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume() }
                }
            }

            // Ended while the profile was saved. `disconnect()` had no tunnel to
            // stop then, so the start itself must not happen.
            guard await standing() == .wanted else { throw CancellationError() }
            try mgr.connection.startVPNTunnel()
        } catch {
            // The profile and the keys are the next dial's by now.
            let now = await standing()
            if now == .replaced { throw error }
            // Tunnel start failed. On-demand was never armed above, so there is
            // no live rule to disarm — but defensively clear it and wipe the
            // shared secrets so a half-built local state can never outlive the
            // server-side peer VpnViewModel is about to release.
            mgr.onDemandRules = nil
            mgr.isOnDemandEnabled = false
            TunnelBreakerStore.shared.setOnDemandArmed(false)
            mgr.saveToPreferences { _ in }
            deleteSharedSecret(account: "wg_private_key")
            deleteSharedSecret(account: "wg_preshared_key")
            deleteSharedSecret(account: Self.heartbeatTokenAccount)
            // A sign-out scrubbed the profile (D-13) before the save above.
            if now == .ended { scrubHeartbeatCredentials() }
            throw (error as NSError).domain.hasPrefix("NE") ? VPNManagerError.setupRefused : error
        }
    }

    // MARK: - Live rebuild (Mobile-Client #159)

    // `TunnelProfileSnapshot` (what `snapshotRunningProfile` captures and
    // `restoreProfile` puts back) lives in TunnelProfileSnapshot.swift, so the
    // unit tests can check that it never prints its keys.

    /// True when the persisted profile carries a PROTOCOL-level flag that no
    /// longer matches the user's setting. iOS applies `excludeLocalNetworks`
    /// only when a tunnel STARTS (see `applyKillSwitchFlag`), so a Local Network
    /// Sharing change cannot be swapped in place — the caller must use the
    /// restart path for that one setting. `includeAllNetworks` is deliberately
    /// not consulted: the kill switch is pushed at runtime by
    /// `applyKillSwitchFlag`, never by a rebuild.
    var liveProfileNeedsRestart: Bool {
        guard let mgr = manager,
              let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else { return true }
        return proto.excludeLocalNetworks != UserDefaults.standard.bool(forKey: "local_network_sharing")
    }

    /// Capture the live session's profile + secrets so `restoreProfile` can put
    /// them back without a server round-trip. Throws `noLiveSession` unless a
    /// session is `.connected` with a complete profile.
    func snapshotRunningProfile() throws -> TunnelProfileSnapshot {
        guard let mgr = manager,
              mgr.connection.status == .connected,
              let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol,
              let raw = proto.providerConfiguration,
              raw["wg-config"] as? String != nil,
              let serverAddress = proto.serverAddress, !serverAddress.isEmpty else {
            throw VPNManagerError.noLiveSession
        }
        let providerConfiguration = raw.compactMapValues { $0 as? String }
        guard let privateKey = readSharedSecret(account: "wg_private_key"), !privateKey.isEmpty else {
            throw VPNManagerError.keychainUnavailable
        }
        var presharedKey: String?
        let pskRef = providerConfiguration["wg-preshared-key-ref"] ?? ""
        if !pskRef.isEmpty {
            guard let psk = readSharedSecret(account: pskRef), !psk.isEmpty else {
                throw VPNManagerError.keychainUnavailable
            }
            presharedKey = psk
        }
        return TunnelProfileSnapshot(providerConfiguration: providerConfiguration,
                                     serverAddress: serverAddress,
                                     privateKey: privateKey,
                                     presharedKey: presharedKey)
    }

    /// REBUILD (Mobile-Client #159): replace the peer of the LIVE session in
    /// place. The session — and with it `includeAllNetworks` and the armed
    /// on-demand rule — never goes away, so nothing is exposed during the
    /// switch. Same requested-vs-granted PQ guard and the SAME PSK decision as
    /// `connect` (`resolveEffectivePsk`). Order: secrets under the same keychain
    /// refs → persist the profile with on-demand UNTOUCHED (an OS re-dial later
    /// starts the NEW peer) → ask the extension to `WireGuardAdapter.update` the
    /// running utun. On any throw the caller restores the snapshot it took first.
    func swapConfig(config: VPNConnectionConfig) async throws {
        try config.validate()
        let userRequestedPQ = UserDefaults.standard.object(forKey: "quantum_protection") as? Bool ?? true
        if userRequestedPQ && config.quantumEnabled != true {
            BirdoPQManager.shared.recordDisabled()
            throw VPNManagerError.quantumHandshakeFailed(.serverNotPostQuantum)
        }
        let effectivePsk = try resolveEffectivePsk(config)
        var providerConfiguration: [String: String] = [
            "wg-config": buildRedactedWireGuardConfig(config),
            "wg-private-key-ref": "wg_private_key",
            "wg-preshared-key-ref": (effectivePsk?.isEmpty == false) ? "wg_preshared_key" : "",
            "hb-client-version": Self.heartbeatClientVersion(),
            // Same marker as connect() (LIVE-PORT53). It rides the reconfigure
            // message too, which copies every entry of this dictionary.
            WireGuardPort.endpointPortSourceKey: WireGuardPort.endpointPortFromServer,
        ]
        if let keyId = config.keyId, !keyId.isEmpty {
            providerConfiguration["hb-key-id"] = keyId
        }
        // MR-2524, as in connect(): persisted, and carried by the reconfigure.
        providerConfiguration[TunnelHeartbeatPolicy.multiHopKey] = config.multiHop != nil ? "1" : "0"
        for (key, value) in parkHeartbeatToken() {
            providerConfiguration[key] = value
        }
        try await applyLiveProfile(providerConfiguration: providerConfiguration,
                                   serverAddress: config.serverAddress,
                                   privateKey: config.privateKey,
                                   presharedKey: effectivePsk)
    }

    /// Put a snapshot back on the RUNNING session (the revert half of a swap).
    /// Persists first, then reconfigures: a `reconfigureRefused` throw therefore
    /// means the persisted profile IS the snapshot again, so an OS re-dial lands
    /// on the previous peer; any other throw means it may not be.
    func restoreProfile(_ snapshot: TunnelProfileSnapshot) async throws {
        var providerConfiguration = snapshot.providerConfiguration
        // A token refreshed since the snapshot is the one the extension should
        // heartbeat with — parked in the shared keychain, never in the profile
        // (D-13). A snapshot of a profile written by an older build may still
        // carry the token itself; it is dropped here.
        providerConfiguration.removeValue(forKey: "hb-access-token")
        providerConfiguration.removeValue(forKey: "hb-access-token-ref")
        for (key, value) in parkHeartbeatToken() {
            providerConfiguration[key] = value
        }
        try await applyLiveProfile(providerConfiguration: providerConfiguration,
                                   serverAddress: snapshot.serverAddress,
                                   privateKey: snapshot.privateKey,
                                   presharedKey: snapshot.presharedKey)
    }

    private func applyLiveProfile(providerConfiguration: [String: String],
                                  serverAddress: String,
                                  privateKey: String,
                                  presharedKey: String?) async throws {
        guard let mgr = manager,
              let session = mgr.connection as? NETunnelProviderSession,
              session.status == .connected,
              let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else {
            throw VPNManagerError.noLiveSession
        }
        // 1. Secrets, under the SAME refs the running extension already reads.
        guard writeSharedSecret(account: "wg_private_key", value: privateKey) else {
            throw VPNManagerError.keychainUnavailable
        }
        if let psk = presharedKey, !psk.isEmpty {
            guard writeSharedSecret(account: "wg_preshared_key", value: psk) else {
                throw VPNManagerError.keychainUnavailable
            }
        } else {
            deleteSharedSecret(account: "wg_preshared_key")
        }
        // The rule goes along with the save below, also one that somebody has
        // switched off outside the app: what comes of it is read at the end.
        defer { refreshKillSwitchState() }
        // 2. Persist. onDemandRules / isOnDemandEnabled / includeAllNetworks are
        //    deliberately NOT touched: the kill switch stays armed for the whole
        //    swap. That is the entire point of this method. Saving while
        //    connected does not restart the session; the running tunnel is
        //    reconfigured in step 3, and the persisted profile is what an OS
        //    re-dial would start.
        let edit = profileEdits.begin()
        var persisted: [String: Any] = [:]
        for (key, value) in providerConfiguration { persisted[key] = value }
        proto.providerConfiguration = persisted
        proto.serverAddress = serverAddress
        try await ProfileSave.run(
            change: {
                mgr.protocolConfiguration = proto
                let store = TunnelBreakerStore.shared
                if let before = store.onDemandMark.beforeSave(withRule: mgr.isOnDemandEnabled) {
                    store.setOnDemandMark(before)
                }
                try await Self.save(mgr)
            },
            reload: { try await self.reload(mgr, keepingRuleFor: edit) },
            isWanted: { self.profileEdits.isLatest(edit) })
        // 3. Reconfigure the running tunnel. Keychain REFS ride the message,
        //    never the material — exactly as providerConfiguration does; the
        //    access token already rides providerConfiguration (reviewed at
        //    connect()).
        var message: [String: Any] = ["cmd": "reconfigure", "server": serverAddress]
        for (key, value) in providerConfiguration { message[key] = value }
        let data = try JSONSerialization.data(withJSONObject: message)
        let (ok, refusal): (Bool, String?) = try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<(Bool, String?), Error>) in
            do {
                try session.sendProviderMessage(data) { response in
                    guard let response,
                          let json = try? JSONSerialization.jsonObject(with: response) as? [String: Any] else {
                        cont.resume(returning: (false, "no reply from tunnel"))
                        return
                    }
                    cont.resume(returning: ((json["ok"] as? Bool) ?? false, json["error"] as? String))
                }
            } catch {
                cont.resume(throwing: error)
            }
        }
        guard ok else {
            throw VPNManagerError.reconfigureRefused(refusal ?? "tunnel refused the reconfigure")
        }
    }

    /// `saveToPreferences`, waited for.
    private static func save(_ mgr: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            mgr.saveToPreferences { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }
    }

    /// The system's copy of the profile in the place of the app's, for a second
    /// try to save (`ProfileSave`). The rule that dials the VPN again is then
    /// the one the app has set, not the one iOS had.
    ///
    /// - Parameter edit: a change that leaves the rule as the app has it. nil
    ///   for one that sets the rule itself.
    private func reload(_ mgr: NETunnelProviderManager, keepingRuleFor edit: Int? = nil) async throws {
        let dialsAgain = mgr.isOnDemandEnabled
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            mgr.loadFromPreferences { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }
        // On the main queue, as a Disconnect: it comes before or after.
        await MainActor.run {
            guard dialsAgain, let edit, self.profileEdits.isLatest(edit) else {
                self.keepRuleOff()
                return
            }
            let connectRule = NEOnDemandRuleConnect()
            connectRule.interfaceTypeMatch = .any
            self.manager?.onDemandRules = [connectRule]
            self.manager?.isOnDemandEnabled = true
        }
    }

    /// The PSK a session actually uses — shared by `connect()` and `swapConfig`
    /// so an in-place rebuild can never make a different decision from a fresh
    /// dial (the twin-drift class of bug). Bilateral ML-KEM first; FAIL CLOSED
    /// when the server said PQ but decapsulation failed; else the server's
    /// classical PSK; else none.
    private func resolveEffectivePsk(_ config: VPNConnectionConfig) throws -> String? {
        // AUDIT-C1: prefer a true bilateral PQ PSK over the server-provided
        // classical one. `tryDecapsulate` returns nil only for a session that
        // is not post-quantum, in which case we fall back to `presharedKey`.
        let pqPsk: String?
        do {
            pqPsk = try BirdoPQManager.shared.tryDecapsulate(
                quantumEnabled: config.quantumEnabled ?? false,
                rosenpassPublicKeyBase64: config.rosenpassPublicKey,
                rosenpassEndpointBase64: config.rosenpassEndpoint,
                pqKeyConfirmTag: config.pqKeyConfirmTag,
                publicKey: config.pqUploadedKey
            )
        } catch {
            // FAIL CLOSED. The server said this session IS post-quantum, and we
            // could not complete the decapsulation — so the bilateral PQ PSK does
            // not exist. Falling through to `config.presharedKey` here would
            // silently substitute the TLS-delivered CLASSICAL key while the app
            // still reports quantum protection, which is exactly the
            // harvest-now-decrypt-later property the feature exists to defeat.
            // Desktop (commands/vpn.rs) and Android (BirdoVpnService.kt) both
            // abort; iOS was the only platform that downgraded in silence.
            //
            // MR-2287: and WITH the reason. `tryDecapsulate` used to collapse
            // every cause (no or malformed ciphertext, a bad nonce, no keypair,
            // rc != BIRDO_PQ_OK) into the nil a classical session returns, so
            // the user, support and any report saw one undifferentiated failure.
            // MR-2597: a key-confirmation tag that does not match is one of
            // them (`.keyMismatch`): thrown here, before the classical
            // `presharedKey` below is ever read. Shown, not auto-retried
            // (MR-1948), and no relay retry: it is not a tunnel that never
            // answered.
            BirdoPQManager.shared.recordDisabled()
            throw VPNManagerError.quantumHandshakeFailed(error as? PQFailure ?? .deriveFailed)
        }
        if let pqPsk { return pqPsk }
        if config.quantumEnabled == true {
            // Unreachable while `tryDecapsulate` keeps its contract (nil only
            // for a classical session). Kept so a future nil can never become
            // a silent downgrade.
            BirdoPQManager.shared.recordDisabled()
            throw VPNManagerError.quantumHandshakeFailed(.deriveFailed)
        }
        if let serverPsk = config.presharedKey, !serverPsk.isEmpty {
            BirdoPQManager.shared.recordServerProvided()
            return serverPsk
        }
        BirdoPQManager.shared.recordDisabled()
        return nil
    }

    /// Never fabricate a plausible version: a "1.0.0" fallback is exactly the
    /// hardcoded value that defeated the iOS version floor once already
    /// (adaptive-transport rollout). An impossible sentinel is filterable
    /// server-side; a real-looking one corrupts version attribution.
    /// MUST stay in lockstep with PacketTunnelProvider's fallback.
    private static func heartbeatClientVersion() -> String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return (raw?.isEmpty == false) ? raw! : "0.0.0-unknown"
    }

    /// Read a tunnel secret back from the shared access group — the query
    /// `takeExtensionFailure` uses, without the consume. Only the live-rebuild
    /// snapshot needs it: the previous session's keys have to survive a swap
    /// that turns out to need reverting.
    private func readSharedSecret(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.sharedKeychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: Self.sharedKeychainAccessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Write the current access token to the shared keychain for the tunnel
    /// extension's heartbeat, and return the provider-configuration entry that
    /// names it. Empty when there is no token or the write failed: the
    /// extension then simply runs without a heartbeat, as it did for a host
    /// build that passed none. Never the token itself (D-13).
    private func parkHeartbeatToken() -> [String: String] {
        guard let token = KeychainService.shared.accessToken, !token.isEmpty else {
            deleteSharedSecret(account: Self.heartbeatTokenAccount)
            return [:]
        }
        guard writeSharedSecret(account: Self.heartbeatTokenAccount, value: token) else {
            return [:]
        }
        return ["hb-access-token-ref": Self.heartbeatTokenAccount]
    }

    /// Remove every account/session identifier from the PERSISTED VPN profile
    /// and delete the parked heartbeat token. Called on sign-out and after
    /// account deletion (AuthViewModel.completeLocalLogout), after the tunnel
    /// is down.
    ///
    /// Audit 2026-09-29, D-13: the profile (system VPN preferences) used to
    /// keep the bearer token and the connection key id after the account that
    /// owned them was signed out or erased. Works on the in-memory manager
    /// when there is one, so the on-demand disarm `disconnect()` just made is
    /// saved with it and can never be overwritten by a stale reload.
    func scrubHeartbeatCredentials() {
        deleteSharedSecret(account: Self.heartbeatTokenAccount)
        if let mgr = manager {
            scrubHeartbeatCredentials(in: mgr)
            return
        }
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let self, let mgr = managers?.first else { return }
            self.scrubHeartbeatCredentials(in: mgr)
        }
    }

    private func scrubHeartbeatCredentials(in mgr: NETunnelProviderManager) {
        guard let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol,
              var providerConfig = proto.providerConfiguration,
              Self.heartbeatProfileKeys.contains(where: { providerConfig[$0] != nil }) else { return }
        for key in Self.heartbeatProfileKeys {
            providerConfig.removeValue(forKey: key)
        }
        proto.providerConfiguration = providerConfig
        mgr.protocolConfiguration = proto
        mgr.saveToPreferences { error in
            if let error {
                debugLog("[VPNManager] heartbeat credential scrub failed: %@", error.localizedDescription)
            }
        }
    }

    func disconnect() {
        // SEC: wipe shared secrets from keychain — the kernel tunnel has
        // already consumed them; nothing else needs them after disconnect.
        deleteSharedSecret(account: "wg_private_key")
        deleteSharedSecret(account: "wg_preshared_key")
        deleteSharedSecret(account: Self.heartbeatTokenAccount)

        guard let mgr = manager else {
            stopLock.withLock { stopWaits = true }
            return
        }

        // ORDER MATTERS: on-demand must be disabled *and persisted* BEFORE the
        // tunnel is stopped. Stopping first leaves the on-demand rule live, so
        // iOS immediately re-dials the tunnel it was just told to tear down and
        // the user's explicit disconnect bounces straight back to connected.
        profileEdits.begin(rule: false)
        mgr.isOnDemandEnabled = false
        mgr.onDemandRules = nil
        // Mirror the disarm for the tunnel extension, which cannot read
        // `isOnDemandEnabled` itself and uses this to decide whether an
        // extension-side teardown is a recovery or a re-dial.
        TunnelBreakerStore.shared.setOnDemandArmed(false)
        // `mgr` is not Sendable, so it is re-read through `self` inside the
        // completion rather than captured — the same pattern `ensureManager()`
        // already uses for this type.
        mgr.saveToPreferences { [weak self] error in
            if let error {
                // Persisting the on-demand-disabled state failed; the rule may
                // still be live and re-dial after the stop below. Surface it
                // instead of swallowing silently.
                debugLog("[VPNManager] disconnect saveToPreferences failed: %@", error.localizedDescription)
            }
            // Stop on BOTH paths — a failed save must never leave the tunnel up.
            self?.manager?.connection.stopVPNTunnel()
        }
    }

    /// Push the kill-switch flag into the persisted VPN configuration WITHOUT
    /// rebuilding the tunnel (Android parity, §0.6 path 1: kill switch is a
    /// runtime flag push, never a reconnect). The part that matters — what
    /// happens when the tunnel DROPS — is the on-demand rule set, and that
    /// applies from the moment the preferences save lands: ON re-dials and
    /// keeps traffic tunnelled; OFF lets a drop fall back to the open network.
    /// `includeAllNetworks`/`enforceRoutes` are persisted here too, but iOS
    /// honours protocol-level changes only from the next tunnel start.
    ///
    /// On-demand is armed only while a session is live: arming it with the
    /// tunnel down would make iOS immediately dial a VPN the user has not
    /// asked for (toggling the kill switch while disconnected must not
    /// connect). Disarming is always safe. No-op when no VPN configuration
    /// exists yet — connect() reads the persisted UserDefaults value anyway.
    ///
    /// A save that iOS refuses gets a second try on the system's own copy
    /// (`ProfileSave`).
    func applyKillSwitchFlag(_ enabled: Bool) {
        let edit = profileEdits.begin(rule: enabled)
        ProfileSave.run(
            change: { [weak self] saved in self?.saveKillSwitchFlag(enabled, saved) },
            reload: { [weak self] loaded in
                self?.manager?.loadFromPreferences { [weak self] error in
                    let isLoaded = error == nil
                    // On the main queue, as a Disconnect: it comes before or after.
                    DispatchQueue.main.async { [weak self] in
                        self?.keepRuleOff()
                        loaded(isLoaded)
                    }
                }
            },
            isWanted: { [weak self] in self?.profileEdits.isLatest(edit) ?? false },
            // The system's copy, saved or not — never the in-memory edit.
            done: { [weak self] _ in self?.refreshKillSwitchState() })
    }

    /// A Disconnect while the profile was loaded: the loaded copy can have the
    /// rule again that the Disconnect took off. No later save may carry it.
    private func keepRuleOff() {
        guard profileEdits.isRuleOff, let mgr = manager else { return }
        mgr.onDemandRules = nil
        mgr.isOnDemandEnabled = false
    }

    /// The change itself, on the copy of the profile this app holds, and its save.
    private func saveKillSwitchFlag(_ enabled: Bool, _ saved: @escaping @Sendable (Bool) -> Void) {
        guard let mgr = manager else { return }
        if let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol {
            // Local Network Sharing is carried over from the profile, never
            // re-read: a pending change to it needs a restart, and
            // `liveProfileNeedsRestart` detects that by the difference.
            Self.applyKillSwitchFlags(.forProfile(killSwitch: enabled,
                                                  localNetworkSharing: proto.excludeLocalNetworks),
                                      to: proto)
            mgr.protocolConfiguration = proto
        }
        let status = mgr.connection.status
        let sessionActive = status == .connected || status == .connecting || status == .reasserting
        if enabled && sessionActive {
            let connectRule = NEOnDemandRuleConnect()
            connectRule.interfaceTypeMatch = .any
            mgr.onDemandRules = [connectRule]
            mgr.isOnDemandEnabled = true
            // Tell the extension that the rule may be live. From the moment it
            // is, an extension-side `cancelTunnelWithError` is a RE-DIAL, not a
            // stop — which is what the circuit breaker has to know to avoid
            // feeding the loop. See `PacketTunnelProvider.handleDataPlaneFailure`.
            // The save below can be refused, and iOS can stop this app before
            // it is made: only the reading that follows it says "armed".
            TunnelBreakerStore.shared.setOnDemandMark(.unsure)
        } else if !enabled {
            mgr.onDemandRules = nil
            mgr.isOnDemandEnabled = false
            TunnelBreakerStore.shared.setOnDemandArmed(false)
        }
        mgr.saveToPreferences { error in
            if let error {
                debugLog("[VPNManager] applyKillSwitchFlag saveToPreferences failed: %@",
                         error.localizedDescription)
            }
            saved(error == nil)
        }
    }

    /// MR-1728: write the kill switch's protocol flags, decided by
    /// `KillSwitchProfileFlags`, onto the profile. The three sites that used to
    /// set `includeAllNetworks` / `enforceRoutes` by hand (`connect`,
    /// `applyKillSwitchFlag`, `failOpenAndStop`) all come through here, so an
    /// exemption can no longer be set on one path and left at Apple's default
    /// on another. Like `includeAllNetworks`, iOS applies them from the next
    /// tunnel start. `excludeLocalNetworks` comes through here too (MR-953 F2),
    /// because it only works next to `enforceRoutes`.
    private static func applyKillSwitchFlags(_ flags: KillSwitchProfileFlags,
                                             to proto: NETunnelProviderProtocol) {
        proto.includeAllNetworks = flags.includeAllNetworks
        proto.enforceRoutes = flags.enforceRoutes
        proto.excludeLocalNetworks = flags.excludeLocalNetworks
        proto.excludeAPNs = flags.excludeAPNs
        proto.excludeCellularServices = flags.excludeCellularServices
        if #available(iOS 17.4, macOS 14.4, *) {
            proto.excludeDeviceCommunication = flags.excludeDeviceCommunication
        }
    }

    /// CIRCUIT-BREAKER FAIL-OPEN (P1-ios-redial-loop-blackhole).
    ///
    /// Called by `VpnViewModel.checkCircuitBreaker()` when the tunnel extension
    /// has left a tripped breaker record. Puts the device back on the open
    /// network, in the order that ordering actually requires:
    ///
    ///   1. clear `includeAllNetworks` on the persisted profile (`enforceRoutes`
    ///      stays on since MR-953 F2: it only routes while a tunnel is up and
    ///      blocks nothing when it is down),
    ///   2. disarm the on-demand rule **and persist it**,
    ///   3. only then stop the tunnel.
    ///
    /// Stopping first would leave the rule live and iOS would re-dial the tunnel
    /// we just tore down — the same ordering bug `disconnect()` documents, and
    /// the exact shape of the loop being fixed. Step 1 is belt-and-braces: even
    /// if the save in step 2 fails, no blocking flag survives in the profile.
    ///
    /// This does NOT touch the user's `kill_switch` preference in UserDefaults.
    /// It clears the flags on the *live profile* only; the next `connect()`
    /// re-reads the preference and re-applies it, so a user who wants the kill
    /// switch still has it on their next session.
    /// - Returns: `false` when there is no loaded VPN configuration to act on
    ///   yet (cold start races `loadManager()`'s async completion). The caller
    ///   MUST treat that as "not applied" and try again on the next tick —
    ///   latching on a no-op is how a fail-open silently fails to happen.
    @discardableResult
    func failOpenAndStop() -> Bool {
        guard let mgr = manager else {
            debugLog("[VPNManager] failOpenAndStop: no manager loaded yet — caller must retry")
            return false
        }
        debugLog("[VPNManager] circuit breaker tripped — failing OPEN (disarming on-demand, clearing kill-switch flags, stopping)")
        profileEdits.begin(rule: false)
        if let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol {
            Self.applyKillSwitchFlags(.forProfile(killSwitch: false,
                                                  localNetworkSharing: proto.excludeLocalNetworks),
                                      to: proto)
            mgr.protocolConfiguration = proto
        }
        mgr.isOnDemandEnabled = false
        mgr.onDemandRules = nil
        TunnelBreakerStore.shared.setOnDemandArmed(false)
        mgr.saveToPreferences { [weak self] error in
            if let error {
                debugLog("[VPNManager] failOpenAndStop saveToPreferences failed: %@",
                         error.localizedDescription)
            }
            // Stop on BOTH paths — a failed save must never leave a dead tunnel
            // up, which is the state that was blackholing traffic.
            self?.manager?.connection.stopVPNTunnel()
        }
        return true
    }

    /// Whether the keys the profile names are stored: without them iOS cannot
    /// start the VPN by itself. nil while the profile is not loaded yet, and
    /// when the keychain does not say (`LostVPNKey`).
    var hasTunnelKeys: Bool? {
        guard let proto = manager?.protocolConfiguration as? NETunnelProviderProtocol else { return nil }
        // The same names, with the same meaning, as in the extension's start.
        let named = proto.providerConfiguration ?? [:]
        let accounts = [(named["wg-private-key-ref"] as? String) ?? "wg_private_key",
                        (named["wg-preshared-key-ref"] as? String) ?? ""]
        return LostVPNKey.hasKeys(accounts.filter { !$0.isEmpty }.map { account in
            KeychainService.shared.lookup(service: Self.sharedKeychainService, account: account,
                                          group: Self.sharedKeychainAccessGroup)
        })
    }

    /// Whether a tunnel runs under the profile, as the system says it now. nil
    /// while the profile is not loaded yet, or there is none.
    var tunnelIsUp: Bool? {
        guard let status = manager?.connection.status else { return nil }
        return status == .connected || status == .reasserting
    }

    /// The system has no tunnel of ours, and none is starting or stopping. The
    /// same without a profile: there is nothing to stop then.
    var tunnelIsDown: Bool {
        guard let status = manager?.connection.status else { return true }
        return status == .disconnected || status == .invalid
    }

    /// Ask the extension whether its tunnel answers (`TunnelQuestion`). No
    /// reply in time is a no.
    func tunnelAnswers() async -> Bool {
        guard let session = manager?.connection as? NETunnelProviderSession else { return false }
        let (replies, reply) = AsyncStream.makeStream(of: Bool.self)
        do {
            try session.sendProviderMessage(Data(TunnelQuestion.message.utf8)) { data in
                reply.yield(TunnelQuestion.isYes(data))
                reply.finish()
            }
        } catch {
            debugLog("[VPNManager] tunnelAnswers sendProviderMessage failed: %@", error.localizedDescription)
            return false
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(TunnelQuestion.timeout))
            reply.finish()
        }
        defer { deadline.cancel() }
        for await answers in replies { return answers }
        return false
    }

    /// Query the PacketTunnel extension for live transfer stats via the
    /// `NETunnelProviderSession.sendProviderMessage("stats")` IPC channel.
    /// Returns `(0, 0)` if the tunnel is down or the IPC call fails.
    func currentStats() async -> (rx: Int64, tx: Int64) {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else {
            return (0, 0)
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<(Int64, Int64), Never>) in
            do {
                try session.sendProviderMessage(Data("stats".utf8)) { responseData in
                    guard let data = responseData,
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        cont.resume(returning: (0, 0))
                        return
                    }
                    let rx = (json["rx"] as? NSNumber)?.int64Value ?? 0
                    let tx = (json["tx"] as? NSNumber)?.int64Value ?? 0
                    cont.resume(returning: (rx, tx))
                }
            } catch {
                // IPC to the tunnel extension failed even though the session
                // reported .connected. Log so a transient tunnel/permission
                // failure isn't silently indistinguishable from zero traffic.
                debugLog("[VPNManager] currentStats sendProviderMessage failed: %@", error.localizedDescription)
                cont.resume(returning: (0, 0))
            }
        }
    }

    // MARK: - Shared Tunnel Secrets (host ↔ extension keychain)

    /// Write a tunnel secret into the shared access group with the same
    /// attribute posture as `KeychainService` (data-protection keychain,
    /// AfterFirstUnlockThisDeviceOnly so the extension can read it while the
    /// device is locked, never synced to iCloud). Owned here rather than in
    /// `KeychainService` so both sides of the C1 fix pin the SAME
    /// fully-qualified group literal.
    @discardableResult
    private func writeSharedSecret(account: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        deleteSharedSecret(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.sharedKeychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessGroup as String: Self.sharedKeychainAccessGroup,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// Read (and clear) the failure the tunnel extension recorded.
    ///
    /// The appex cannot talk to the app directly and its `os_log` output is
    /// invisible to a TestFlight user, so it leaves the reason in the shared
    /// keychain. Consumed on read: a stale reason attributed to a later,
    /// unrelated attempt would be worse than none.
    func takeExtensionFailure() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.sharedKeychainService,
            kSecAttrAccount as String: "last_tunnel_error",
            kSecAttrAccessGroup as String: Self.sharedKeychainAccessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let reason = String(data: data, encoding: .utf8) else { return nil }
        deleteSharedSecret(account: "last_tunnel_error")
        return reason
    }

    private func deleteSharedSecret(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.sharedKeychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: Self.sharedKeychainAccessGroup,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Private

    private func loadManager() {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let self else { return }
            if let existing = managers?.first {
                self.manager = existing
                self.observeStatus(existing)
                // finding #4/#7: NEVPNStatusDidChange is NOT replayed for an
                // already-settled session, so a relaunch under a live tunnel
                // would otherwise never seed isConnected. Push the current
                // status through the pipeline now. (The `onStatusChange` didSet
                // covers the reverse race where the callback is assigned after
                // this completion already ran.)
                let status = existing.connection.status
                DispatchQueue.main.async {
                    guard !self.takeWaitingStop() else { return self.disconnect() }
                    self.onStatusChange?(status)
                    // The rule may have changed while the app was closed, and
                    // no status change follows a launch under a live tunnel.
                    self.refreshKillSwitchState()
                }
            }
            // MR-2568: bring a profile an older build saved up to the current
            // flags, once. On the SAME manager object just stored in `manager`,
            // so a later save through it can never write the old flags back.
            self.migrateSavedProfileFlags(managers?.first)
        }
    }

    /// Clear an on-demand rule left behind by a previous run.
    ///
    /// On-demand lives in the SYSTEM VPN profile, not in the app: it survives
    /// app restarts, reinstalls and updates. A rule armed by an older build --
    /// which armed on `NEVPNStatus.connected`, before any handshake -- therefore
    /// keeps re-dialling a tunnel that can never come up, and shipping the fix
    /// does not rescue anyone who already has one, because the app never looks
    /// at it on launch.
    ///
    /// Only disarms while no session is live. A genuinely connected tunnel keeps
    /// its rule; the kill switch is only meaningful for the duration of a
    /// session anyway, which is the invariant `applyKillSwitchFlag` already
    /// enforces when arming.
    private func disarmStaleOnDemand(_ mgr: NETunnelProviderManager) {
        let status = mgr.connection.status
        let sessionLive = status == .connected || status == .connecting || status == .reasserting
        guard !sessionLive, mgr.isOnDemandEnabled else { return }
        debugLog("[VPNManager] clearing a stale on-demand rule from a previous session")
        mgr.isOnDemandEnabled = false
        mgr.onDemandRules = nil
        TunnelBreakerStore.shared.setOnDemandArmed(false)
        mgr.saveToPreferences { error in
            if let error {
                debugLog("[VPNManager] failed clearing stale on-demand: %@", error.localizedDescription)
            }
        }
    }

    private func ensureManager() async throws -> NETunnelProviderManager {
        if let mgr = manager { return mgr }

        // `NETunnelProviderManager` is not Sendable, so it can't be handed back
        // through the continuation (`resume(returning:)` takes a `sending`
        // value, and `mgr` has already escaped into `self.manager`). Resume
        // with Void and re-read the stored manager instead — the same property
        // the rest of this type already reads.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
                if let error {
                    cont.resume(throwing: error)
                    return
                }
                let mgr = managers?.first ?? NETunnelProviderManager()
                self?.manager = mgr
                self?.observeStatus(mgr)
                self?.disarmStaleOnDemand(mgr)
                // finding #4/#7: replay the settled status for an existing
                // (already-connected) session the same way loadManager() does.
                // A freshly-constructed manager reports .invalid, which
                // handleStatusChange treats as "not connected" — harmless.
                if let self {
                    let status = mgr.connection.status
                    DispatchQueue.main.async { self.onStatusChange?(status) }
                }
                cont.resume()
            }
        }

        guard let mgr = manager else { throw VPNManagerError.managerUnavailable }
        return mgr
    }

    private func observeStatus(_ manager: NETunnelProviderManager) {
        if let existing = statusObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: manager.connection,
            queue: .main
        ) { [weak self] note in
            // Read status from the notification's object (the connection we
            // registered for) rather than capturing `manager` strongly, which
            // would keep the NETunnelProviderManager alive via self.statusObserver.
            guard let connection = note.object as? NEVPNConnection else { return }
            // Capture WHY the tunnel went down while the reason is still
            // available. iOS reports the extension's own failure here --
            // a missing config, a keychain read the appex could not perform, a
            // crashed provider -- and nothing was reading it, so a tunnel that
            // died on startup was indistinguishable from one that simply never
            // came up. That is the difference between a diagnosable failure and
            // a silent re-dial loop.
            if connection.status == .disconnected {
                if let err = connection.value(forKey: "lastDisconnectError") as? NSError {
                    debugLog("[VPNManager] tunnel disconnected: %@ (domain=%@ code=%ld)",
                             err.localizedDescription, err.domain, err.code)
                    self?.lastDisconnectReason = err.localizedDescription
                } else {
                    self?.lastDisconnectReason = nil
                }
            }
            self?.onStatusChange?(connection.status)
            // A status change can follow a configuration change made outside
            // the app (the VPN switched off in Settings); re-read it.
            self?.refreshKillSwitchState()
        }
    }

    /// Build a WireGuard config string with `PrivateKey` and `PresharedKey`
    /// **omitted** — the tunnel extension fetches those from the shared
    /// keychain so they never get persisted to NEVPN preferences.
    private func buildRedactedWireGuardConfig(_ config: VPNConnectionConfig) -> String {
        var lines: [String] = []
        lines.append("[Interface]")
        for addr in config.addresses {
            lines.append("Address = \(addr)")
        }
        // DNS is never omitted: a tunnel with no DNS line leaves the device on
        // its current (ISP / captive Wi-Fi) resolver while tunnelled — a DNS
        // leak. Android's `resolveDnsServers` falls back the same way.
        let dnsServers = resolveDnsServers(config)
        lines.append("DNS = \(dnsServers.joined(separator: ", "))")
        // MTU: user override wins, else the server value, else WireGuard's 1420
        // default — clamped to the same 1280...1500 window Android enforces.
        // Previously the user's MTU setting was collected but never applied.
        let userMtu = UserDefaults.standard.integer(forKey: "wg_mtu")
        let effectiveMtu = min(max(userMtu > 0 ? userMtu : (config.mtu ?? 1420), 1280), 1500)
        lines.append("MTU = \(effectiveMtu)")

        lines.append("")
        lines.append("[Peer]")
        lines.append("PublicKey = \(config.publicKey)")
        // The server's own port, always (LIVE-PORT53): the port is no longer a
        // setting, and a "53" or custom port an older build saved is never
        // read. The profile says so with `WireGuardPort.endpointPortSourceKey`.
        lines.append("Endpoint = \(endpointString(host: config.serverAddress, port: config.serverPort))")
        // The route contract (MR-953): no entries -> the full tunnel; ::/0 and
        // 0.0.0.0/0 always (IPv6 blackholed on a v4-only node, no silent split
        // tunnel); every entry as its network address, because WireGuardKit
        // hands AllowedIPs to includedRoutes unmasked. Android enforces the same
        // floors in BirdoVpnService.buildVpnInterface. See TunnelRoutes.
        let allowedIPs = TunnelRoutes.allowedIPs(config.allowedIPs)
        for ip in allowedIPs {
            lines.append("AllowedIPs = \(ip)")
        }
        lines.append("PersistentKeepalive = 25")

        return lines.joined(separator: "\n")
    }

    /// Resolve DNS servers, preferring the user's custom entries.
    /// Mirrors Android's `WireGuardConfigBuilder.resolveDnsServers`. The
    /// predicates live in `TunnelDns` (Foundation-only, unit tested): the
    /// BirdoShield resolver the server hands out is the node's own
    /// tunnel-gateway address, 10.13.13.1, which the RFC1918 rejection used
    /// to discard — so ON resolved through 1.1.1.1 exactly like OFF.
    private func resolveDnsServers(_ config: VPNConnectionConfig) -> [String] {
        let defaults = UserDefaults.standard
        return TunnelDns.resolve(
            serverDns: config.dns,
            tunnelAddresses: config.addresses,
            customDnsEnabled: defaults.bool(forKey: "custom_dns"),
            customPrimary: defaults.string(forKey: "custom_dns_primary") ?? "",
            customSecondary: defaults.string(forKey: "custom_dns_secondary") ?? ""
        )
    }

    /// `host:port`, bracketing IPv6 literals. `Endpoint = fd00::1:51820` is
    /// ambiguous and WireGuard rejects it — it must be `[fd00::1]:51820`.
    private func endpointString(host: String, port: Int) -> String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }
}

// MARK: - Saved-profile flags (MR-2568)

extension VPNManager {
    /// MR-2568: on the first launch after an update, rewrite the flags of the
    /// profile an older build saved (`ProfileFlagsMigration`), once. Called
    /// from `loadManager()`, which runs once per process when
    /// `VPNManager.shared` is first used (`VpnViewModel`, an app-level
    /// `@StateObject`), so it is the launch hook on iOS and macOS alike.
    ///
    /// It never creates a profile and never starts, stops or reconnects the
    /// tunnel. A CONNECTED profile is saved like any other. Apple documents no
    /// effect of a save on a running session (`NEVPNManager.saveToPreferences`,
    /// `NEVPNProtocol.enforceRoutes` / `includeAllNetworks`, "Routing your VPN
    /// network traffic"); its DTS guidance for changed settings is "save, then
    /// reconnect the tunnel" (developer.apple.com/forums/thread/692546). This
    /// file already relies on the same thing: `applyKillSwitchFlag` saves new
    /// protocol flags mid-session, and the live swap saves while connected
    /// without restarting it. So the session keeps running on its old flags,
    /// and the new ones apply from the next tunnel start: from the Settings
    /// app or Control Center, or an in-app connect (which writes the current
    /// flags itself). Kill-switch-OFF profiles, the ones that gain
    /// `enforceRoutes`, never have On Demand armed. Owner device check 3 (a
    /// connected kill-switch-OFF profile saved by a pre-MR-2340 build)
    /// confirms that the save does not drop the session.
    ///
    /// Logs carry counts only.
    private func migrateSavedProfileFlags(_ mgr: NETunnelProviderManager?) {
        ProfileFlagsMigration.run(store: LoadedProfileStore(mgr),
                                  marker: DefaultsProfileFlagsMarker()) { outcome in
            debugLog("[VPNManager] saved-profile flags (MR-2568): rewritten=%ld current=%ld failed=%ld",
                     outcome == .rewritten ? 1 : 0,
                     outcome == .alreadyCurrent ? 1 : 0,
                     outcome == .saveFailed ? 1 : 0)
        }
    }

    /// The profile `loadManager()` loaded, and a save of THAT object. There is
    /// no path here that makes a `NETunnelProviderManager`.
    private final class LoadedProfileStore: SavedProfileStore {
        private let manager: NETunnelProviderManager?
        let profile: SavedProfileFlags?

        init(_ manager: NETunnelProviderManager?) {
            self.manager = manager
            profile = manager.flatMap { LoadedProfile($0) }
        }

        func saveProfile(_ done: @escaping @Sendable (Bool) -> Void) {
            guard let manager else { return done(false) }
            manager.saveToPreferences { error in
                if let error {
                    debugLog("[VPNManager] saved-profile flags (MR-2568): save failed (code %ld), retried at the next launch",
                             (error as NSError).code)
                }
                done(error == nil)
            }
        }
    }

    /// The loaded profile's flags. Written through `applyKillSwitchFlags`, the
    /// one writer `connect`, `applyKillSwitchFlag` and `failOpenAndStop` use,
    /// onto the protocol object the profile already has, so nothing else on
    /// it changes.
    private final class LoadedProfile: SavedProfileFlags {
        private let manager: NETunnelProviderManager
        private let proto: NETunnelProviderProtocol

        init?(_ manager: NETunnelProviderManager) {
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { return nil }
            self.manager = manager
            self.proto = proto
        }

        var flags: KillSwitchProfileFlags {
            get {
                // `excludeDeviceCommunication` exists from iOS 17.4 / macOS
                // 14.4 and `applyKillSwitchFlags` writes it only there. Below
                // that, read the value the decision expects, so a flag the OS
                // cannot hold never makes a profile look out of date.
                let deviceCommunication: Bool
                if #available(iOS 17.4, macOS 14.4, *) {
                    deviceCommunication = proto.excludeDeviceCommunication
                } else {
                    deviceCommunication = !proto.includeAllNetworks
                }
                return KillSwitchProfileFlags(includeAllNetworks: proto.includeAllNetworks,
                                              enforceRoutes: proto.enforceRoutes,
                                              excludeLocalNetworks: proto.excludeLocalNetworks,
                                              excludeAPNs: proto.excludeAPNs,
                                              excludeDeviceCommunication: deviceCommunication,
                                              excludeCellularServices: proto.excludeCellularServices)
            }
            set {
                VPNManager.applyKillSwitchFlags(newValue, to: proto)
                manager.protocolConfiguration = proto
            }
        }
    }
}
// END saved-profile flags (MR-2568)

enum VPNManagerError: Error, LocalizedError {
    case keychainUnavailable
    case managerUnavailable
    /// Quantum Protection is on and no post-quantum key exists for this
    /// session: the server's answer was not post-quantum, or ML-KEM
    /// decapsulation did not yield a key. Surfaced rather than downgraded —
    /// see `connect`. Carries WHICH (MR-2287), and the message shows its code.
    case quantumHandshakeFailed(PQFailure)
    /// A live-rebuild swap/restore was asked for with no `.connected` session
    /// (or an incomplete persisted profile) to swap under. (Mobile-Client #159)
    case noLiveSession
    /// The running tunnel refused an in-place peer swap (Mobile-Client #159).
    /// The previous peer is still what the adapter runs; the caller restores
    /// its snapshot. Carries the extension's payload-free reason only.
    case reconfigureRefused(String)
    /// NetworkExtension refused to save or start the VPN. Its own text is
    /// written for developers ("IPC failed", "permission denied"), and declining
    /// the system's VPN prompt lands here too.
    case setupRefused

    var errorDescription: String? {
        switch self {
        case .keychainUnavailable:
            return "Secure storage unavailable. Restart the app and try again."
        case .managerUnavailable:
            return "VPN configuration unavailable. Restart the app and try again."
        case .quantumHandshakeFailed(.keyMismatch):
            // MR-2597 review L1: Desktop's sentence, never "turn off Quantum
            // Protection"; the code stays, as on every PQ failure.
            return PQFailure.keyMismatchCopy + " (\(PQFailure.keyMismatch.code))"
        case .quantumHandshakeFailed(let reason):
            // The code is a fixed literal (PQFailure), never a key or an
            // address, so it is safe on screen and in a screenshot sent to
            // support, the one place iOS can show the cause today.
            return "Quantum-protected handshake failed (\(reason.code)). Not connecting, because "
                + "continuing would fall back to weaker encryption. Try again, or turn off "
                + "Quantum Protection in Settings to connect without it."
        case .noLiveSession:
            return "No active VPN session to update."
        case .reconfigureRefused(let why):
            return "Couldn't switch the tunnel in place (\(why))."
        case .setupRefused:
            return "BirdoVPN couldn't set up its VPN on this device. If you were asked to allow "
                + "a VPN configuration, choose Allow, then try again."
        }
    }
}

extension DialFailure {
    /// MR-2287: the reason a failed dial is counted under, or nil when the
    /// failure is not one the counts cover (a refusal the server explained, a
    /// lapsed session, the network being offline: each has its own message
    /// and none says anything about the tunnel). Here and not in
    /// FailureCounts.swift because VPNManagerError and APIError live in files
    /// the unit-test bundle cannot compile.
    init?(dialError error: Error) {
        if let error = error as? VPNManagerError {
            switch error {
            case .quantumHandshakeFailed(let reason): self.init(reason)
            case .setupRefused: self = .setupRefused
            case .keychainUnavailable: self = .keychainUnavailable
            case .managerUnavailable, .noLiveSession, .reconfigureRefused: return nil
            }
        } else if let error = error as? APIError, case .quantumKeyUnavailable = error {
            self = .pqKeygenFailed
        } else {
            return nil
        }
    }
}
