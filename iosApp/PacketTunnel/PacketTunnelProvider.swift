import CommonCrypto
import Network
import NetworkExtension
import Security
import WireGuardKit
import os.log

/// WireGuard packet tunnel provider.
///
/// Production wiring:
/// - Uses `WireGuardAdapter` from WireGuardKit to drive the Go tunnel runtime.
/// - PrivateKey & PresharedKey are read from the **shared App Group keychain**
///   (the host app's `VPNManager` writes them there on connect) so they
///   never appear in the NEVPN preferences plaintext blob.
/// - All `os_log` calls use `%{private}@` for any string derived from the
///   config so secrets stay marked-private in sysdiagnose.
/// - Forwards `NEPacketTunnelProvider` → adapter network-settings calls,
///   honouring per-address CIDR for both IPv4 and IPv6.
/// - Implements live transfer-stats IPC for the host app (`stats` message).
/// `@unchecked Sendable` (finding #2): the liveness heartbeat runs in a
/// `Task`, whose closure is `@Sendable` and therefore requires a Sendable
/// `self`. The cross-context mutable state is `heartbeatTask` and
/// `tunnelStartedAt` (via its locked accessor), both guarded by
/// `heartbeatLock`; the lazily-initialised `adapter`, `heartbeatTransport` and
/// `deadKeyProbeSession` are set once and treated as effectively immutable
/// thereafter (the existing stats / wake callbacks already read them
/// off-thread). Mirrors the codebase's
/// `VPNManager: @unchecked Sendable` posture on the host side.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let log = OSLog(subsystem: "app.birdo.vpn.tunnel", category: "tunnel")

    /// Fully-qualified keychain access group shared with the host app.
    /// The entitlement grants `$(AppIdentifierPrefix)app.birdo.vpn`, and on a
    /// PHYSICAL device an explicit `kSecAttrAccessGroup` must name the
    /// team-prefixed group exactly — the bare `"app.birdo.vpn"` literal fails
    /// with errSecMissingEntitlement (-34018), so every real-device tunnel
    /// start died with missingConfig. The simulator does not enforce this,
    /// which is how the unprefixed value ever appeared to work.
    /// MUST stay in lockstep with `VPNManager.sharedKeychainAccessGroup` on
    /// the host side — the two targets do not share source files, so the
    /// constant is declared once per side (team id is pinned in project.yml).
    private static let sharedAccessGroup = "KPUFGR98A5.app.birdo.vpn"

    /// Liveness heartbeat (finding #2). The 30 s keepalive MUST run here, not
    /// in the host app: iOS suspends the host seconds after the device locks,
    /// so a host-app timer stops and the backend reaps the peer after 5 min —
    /// with the kill switch ON (includeAllNetworks) that blackholes ALL device
    /// traffic. The extension lives exactly as long as the tunnel, so it can
    /// keep the peer alive as long as the tunnel is up. Its request leaves
    /// OUTSIDE the tunnel, as in 1.4.40 (`sendHeartbeat`): NetworkExtension
    /// routes the provider's own connections outside its own tunnel.
    private static let heartbeatInterval: TimeInterval = 30
    /// Base URL of the API — same host the host app's APIClient targets.
    private static let apiBaseURL = URL(string: "https://api.birdo.app")!

    /// Serialises access to `heartbeatTask` between `startTunnel`'s completion
    /// and `stopTunnel`, both delivered on NetworkExtension's callback context.
    private let heartbeatLock = NSLock()
    private var heartbeatTask: Task<Void, Never>?

    /// When the tunnel came up, so liveness checks can allow a grace period for
    /// the first handshake instead of tearing down a tunnel that is still
    /// establishing on a slow network. Written on the NetworkExtension callback
    /// context and read from the heartbeat Task — access ONLY via
    /// `tunnelStartedAt` (guarded by `heartbeatLock`, same as `heartbeatTask`).
    private var _tunnelStartedAt: Date?
    private var tunnelStartedAt: Date? {
        get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _tunnelStartedAt }
        set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _tunnelStartedAt = newValue }
    }

    /// MR-2524: the heartbeat's memory of the key it beats for (the reap clock,
    /// the rebuild budget, whether the server has settled the key), and whether
    /// the session is a Multi-Hop pair (`TunnelHeartbeatPolicy.multiHopKey`).
    /// Written on the NetworkExtension callback context and from the heartbeat
    /// Task: same lock as `tunnelStartedAt`.
    private var _heartbeatState = TunnelHeartbeatState()
    private var _heartbeatMultiHop = false
    private var heartbeatMultiHop: Bool {
        get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _heartbeatMultiHop }
        set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _heartbeatMultiHop = newValue }
    }
    /// Review F5: the key the tunnel rides now (set at start and by a
    /// successful reconfigure). A reply about any other key is a late one and
    /// is dropped under the lock, so a swap that lands mid-beat is never torn
    /// down for the key it replaced.
    private var _heartbeatKeyIdInUse: String?
    private var heartbeatKeyIdInUse: String? {
        get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _heartbeatKeyIdInUse }
        set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _heartbeatKeyIdInUse = newValue }
    }

    /// What the running heartbeat sends with, for a held tunnel's check-ins
    /// (`watchHeldTunnel`). Gone with the heartbeat (`stopHeartbeat`).
    private var _heartbeatCredentials: HeartbeatCredentials?
    /// The tunnel the breaker holds, nil while it holds none.
    private var _heldTunnel: HeldTunnel?

    /// This extension cancelled its tunnel (`endTunnel`): the stop that follows
    /// is not the user's. Same lock as `heartbeatTask`.
    private var _endedItself = false
    private var endedItself: Bool {
        get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _endedItself }
        set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _endedItself = newValue }
    }

    /// The adapter has given up resuming while nobody knew the on-demand rule
    /// (`handleResumeExhausted`). Same lock as `heartbeatTask`.
    private var _resumeGaveUp = false
    private var resumeGaveUp: Bool {
        get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _resumeGaveUp }
        set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _resumeGaveUp = newValue }
    }

    /// Identity the circuit breaker attributes failures to: the endpoint host
    /// this tunnel dials (`NEVPNProtocol.serverAddress` — the ENTRY node for a
    /// Multi-Hop session, the only peer this device handshakes with). Keying by
    /// node is what makes "switch to another server" a breaker reset.
    /// Written once in `startTunnel`, read from the heartbeat Task — same lock
    /// as `tunnelStartedAt`.
    private var _breakerNodeId: String = "unknown"
    private var breakerNodeId: String {
        get { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; return _breakerNodeId }
        set { heartbeatLock.lock(); defer { heartbeatLock.unlock() }; _breakerNodeId = newValue }
    }

    /// MR-2342: one dead tunnel is charged to the breaker once. Claimed at the
    /// top of `handleDataPlaneFailure`, reset at each session start (the start
    /// and a reconfigure to a new peer) and when a held tunnel is back. See
    /// `TunnelChargeLatch`.
    private let chargeLatch = TunnelChargeLatch()

    /// The heartbeat's way THROUGH this tunnel or not at all (MR-953 F1,
    /// TunnelHeartbeatTransport). NOT USED yet: it has not run on a device, and
    /// a beat that never arrives costs a working tunnel its key after 12
    /// minutes. Until it has, `sendHeartbeat` goes out as in 1.4.40. Going back
    /// is that one send (TunnelRouteContractGuardTests).
    private lazy var heartbeatTransport = TunnelHeartbeatTransport(provider: self)

    /// What this extension sends OUTSIDE its tunnel: the 30 s beat for now
    /// (`sendHeartbeat`), and the MR-1623 dead-key probe (`probeDeadKey`), by
    /// the owner's decision of 2026-12-05 (MR-2339, option (a)). The probe is
    /// asked only right after the tunnel was judged dead, and it must be
    /// answered then, which only a connection outside the tunnel can be: that
    /// is how a revoked or reaped key is found on a dead tunnel, instead of
    /// minutes later. NetworkExtension routes a URLSession here outside the
    /// tunnel. Ephemeral, no cookie or cache, and SPKI-PINNED
    /// (`DeadKeyProbePinningDelegate`, `HeartbeatPins`): both requests carry
    /// the account's bearer token. Nothing else may use it
    /// (TunnelRouteContractGuardTests).
    private lazy var deadKeyProbeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config,
                          delegate: DeadKeyProbePinningDelegate(),
                          delegateQueue: nil)
    }()

    private lazy var adapter: WireGuardAdapter = {
        let adapter = WireGuardAdapter(with: self) { [weak self] level, message in
            guard let self else { return }
            let type: OSLogType
            switch level {
            case .verbose: type = .debug
            case .error:   type = .error
            }
            // ERRORS are logged PUBLICLY; verbose stays private.
            //
            // These messages were entirely %{private}@, which cost hours on the
            // macOS bring-up: the tunnel failed with a single redacted line
            // reading `wg: <private>`, and recovering it needed a logging
            // configuration profile installed by hand on the test Mac. In the
            // field that is simply undiagnosable.
            //
            // Errors are safe to publish. wireguard-go's error strings describe
            // socket and interface state ("Unable to update bind: listen udp4
            // :0: bind: operation not permitted"), and peer references are
            // already abbreviated to a public-key prefix — a PUBLIC key, by
            // definition. No private key, preshared key or token can reach this
            // closure. Verbose output, which does carry endpoints and per-packet
            // detail, stays redacted.
            //
            // CORRECTION: the reasoning above holds for the `peer` argument but
            // NOT for the wrapped error beside it. wireguard-go logs
            //   device/send.go:135
            //   Errorf("%v - Failed to send handshake initiation: %v", peer, err)
            // and on Apple platforms that `err` originates in
            // `conn.WriteMsgUDP(..., msg.Addr)` (conn/bind_std.go:428, the
            // non-Linux branch), which returns a `*net.OpError` rendering as
            //   write udp 0.0.0.0:0->203.0.113.7:51820: <syscall error>
            // i.e. the VPN server's address and port. Publishing that writes the
            // chosen node into the unified log and into every sysdiagnose taken
            // afterwards, which is exactly what the adapter-start log below
            // already marks %{private}@ to avoid. It also fires precisely when
            // handshakes fail, i.e. on networks already interfering with us.
            //
            // Keep the DISCRIMINANT public and the payload private, the same
            // split `errorDiscriminant` applies to adapter errors. The macOS
            // bring-up failure that motivated public error logging still reads
            // as "Unable to update bind" with no logging profile installed, so
            // field diagnosability is preserved.
            if type == .error {
                os_log("wg: %{public}@ | %{private}@",
                       log: self.log, type: type, Self.logSummary(message), message)
            } else {
                os_log("wg: %{private}@", log: self.log, type: type, message)
            }
        }
        // MR-953 F4: a resume after a network change that cannot re-apply the
        // tunnel's settings leaves the adapter paused while the system still
        // says connected. The adapter retries on a timer, then reports here.
        adapter.onResumeExhausted = { [weak self] in self?.handleResumeExhausted() }
        return adapter
    }()

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        os_log("Starting Birdo VPN tunnel", log: log, type: .info)

        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let savedConfig = proto.providerConfiguration?["wg-config"] as? String else {
            recordFailure("missing wg-config in providerConfiguration")
            completionHandler(TunnelError.missingConfig)
            return
        }
        // LIVE-PORT53: a profile saved by a build up to 1.4.32 can carry the
        // retired "53" or a custom port in its Endpoint, and iOS starts it
        // without the app (on-demand, the Settings app's VPN switch). Such a
        // profile is dialled on the relays' own port instead; one this build
        // wrote names the server's port and passes through untouched.
        let configString = WireGuardPort.dialableConfig(
            savedConfig, providerConfiguration: proto.providerConfiguration)

        // Heartbeat credentials (finding #2). The host parks a fresh token in
        // the SHARED keychain on each connect and names it here
        // (`hb-access-token-ref`); the token itself no longer rides
        // providerConfiguration, which is stored in the system VPN preferences
        // (audit 2026-09-29, D-13). A profile saved by a pre-1.4.32 host still
        // carries `hb-access-token` directly and is honoured until the next
        // connect rewrites it. Absent keyId/token simply means no extension
        // heartbeat — the tunnel still works, it just can't self-report
        // liveness. NEVER log the token.
        let heartbeatKeyId = (proto.providerConfiguration?["hb-key-id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let heartbeatToken = resolveHeartbeatToken(
            ref: proto.providerConfiguration?["hb-access-token-ref"] as? String,
            legacy: proto.providerConfiguration?["hb-access-token"] as? String
        )
        // "0.0.0-unknown", never "1.0.0": a fabricated plausible version
        // defeats any server-side version floor and corrupts attribution (the
        // exact regression the codebase eliminated once). MUST stay in
        // lockstep with VPNManager's fallback.
        let rawHbVersion = proto.providerConfiguration?["hb-client-version"] as? String
        let heartbeatClientVersion = (rawHbVersion?.isEmpty == false) ? rawHbVersion! : "0.0.0-unknown"

        // Circuit-breaker identity (P1-ios-redial-loop-blackhole). `serverAddress`
        // is the endpoint host, already set by the host app on every connect —
        // no new providerConfiguration key, and it is exactly the granularity
        // the breaker wants: failures are per-node, so picking another location
        // starts with a clean budget.
        let breakerNode = (proto.serverAddress?.isEmpty == false) ? proto.serverAddress! : "unknown"
        // MR-2524: the heartbeat decides as the host does, and a drained server
        // ends a Multi-Hop session where it moves a single hop.
        heartbeatMultiHop = TunnelHeartbeatPolicy.multiHop(
            proto.providerConfiguration?[TunnelHeartbeatPolicy.multiHopKey])
        heartbeatKeyIdInUse = heartbeatKeyId

        // Read secrets out of the shared keychain. The IDs are passed via
        // providerConfiguration; the actual material never appears there.
        let privateKeyRef = (proto.providerConfiguration?["wg-private-key-ref"] as? String) ?? "wg_private_key"
        let presharedKeyRef = (proto.providerConfiguration?["wg-preshared-key-ref"] as? String) ?? ""

        guard let privateKey = readSharedKeychain(account: privateKeyRef), !privateKey.isEmpty else {
            recordFailure("private key missing from shared keychain")
            completionHandler(TunnelError.missingConfig)
            return
        }
        // The host app sets `wg-preshared-key-ref` to a non-empty account name
        // ONLY when it actually wrote a PSK. If we cannot read it back, the
        // server still has that PSK configured for this peer, so a tunnel built
        // without it can never complete a handshake — and silently omitting it
        // would be a crypto downgrade if the server ever tolerated it. Fail
        // closed and loudly, matching Android's `WireGuardConfigBuilder`, which
        // throws rather than proceed without an expected PSK.
        var presharedKey: String?
        if !presharedKeyRef.isEmpty {
            guard let psk = readSharedKeychain(account: presharedKeyRef), !psk.isEmpty else {
                recordFailure("preshared key missing from shared keychain")
                completionHandler(TunnelError.missingConfig)
                return
            }
            presharedKey = psk
        }

        // Reconstruct a complete `wg-quick` config (with the keys) and parse
        // it into a WireGuardKit `TunnelConfiguration`. The reconstructed
        // string is NEVER persisted — it lives only in this stack frame
        // until WireGuardAdapter copies it into the Go runtime.
        //
        // SEC NOTE: Swift `String` is immutable + value-typed, so we cannot
        // truly zero its backing buffer. Mitigation: keep the variable in
        // the tightest possible scope (an immediately-invoked closure) so
        // ARC drops the only strong reference the moment the parser is done.
        let tunnelConfiguration: TunnelConfiguration
        do {
            tunnelConfiguration = try {
                let fullConfigString = injectSecrets(
                    into: configString,
                    privateKey: privateKey,
                    presharedKey: presharedKey
                )
                return try TunnelConfiguration(
                    fromWgQuickConfig: fullConfigString,
                    called: "birdo"
                )
            }()
        } catch {
            // Type/case discriminant only — TunnelConfiguration parse errors can
            // carry the offending config LINE, i.e. the private key or PSK.
            recordFailure("config parse failed: \(Self.errorDiscriminant(error))")
            completionHandler(TunnelError.invalidConfig)
            return
        }

        // MR-2342: a new session; its first data-plane failure is charged.
        // Reset before the adapter starts: nothing can charge it before that.
        chargeLatch.reset()
        endedItself = false
        resumeGaveUp = false
        adapter.start(tunnelConfiguration: tunnelConfiguration) { [weak self] adapterError in
            // `self` is deliberately NOT guard-let'd first: NetworkExtension
            // waits on `completionHandler` indefinitely, so any path that
            // returns without calling it wedges the extension in "Connecting"
            // until the system kills it. Every branch below completes.
            if let adapterError {
                // %{private}@, NOT %{public}@: `WireGuardAdapterError.dnsResolution`
                // carries `DNSResolutionError.address` — the VPN server endpoint
                // the user connected to. Logging that publicly writes the chosen
                // exit node into the unified log / sysdiagnose, which is exactly
                // the connection metadata the no-logs policy says does not exist.
                os_log("Adapter start failed: %{private}@",
                       log: self?.log ?? .default, type: .error,
                       String(describing: adapterError))
                // Case name only — `.dnsResolution` carries the server endpoint.
                self?.recordFailure("adapter start failed: \(Self.errorDiscriminant(adapterError))")
                // MR-2829: settings the system never applied make a dead
                // tunnel, charged to the breaker. No tunnel is up to hold, so
                // a trip ends the start with the breaker's error.
                if self?.chargeStartFailure(adapterError, nodeId: breakerNode) == true {
                    completionHandler(TunnelError.circuitBreakerTripped)
                    return
                }
                completionHandler(TunnelError.adapterFailed(String(describing: adapterError)))
                return
            }
            guard let self else {
                // Provider deallocated between start and callback — fail closed
                // rather than report a tunnel nothing is left to manage.
                completionHandler(TunnelError.adapterFailed("provider deallocated"))
                return
            }
            os_log("Tunnel up", log: self.log, type: .info)
            TunnelEndNotifier.clear()
            // finding #2: start the in-extension liveness heartbeat now that
            // the tunnel is up. Only when the host passed a keyId + token.
            // Stamp the start time before the heartbeat begins, so the liveness
            // grace window is measured from when the tunnel actually came up.
            let startedAt = Date()
            self.tunnelStartedAt = startedAt
            self.startPathMonitor()
            self.breakerNodeId = breakerNode
            // MR-2829 review: a handshake on this session spends a trip an
            // earlier start left, so the host leaves this tunnel up.
            self.spendAnEarlierTripOnHandshake(sessionStartedAt: startedAt)
            if let keyId = heartbeatKeyId, !keyId.isEmpty,
               let token = heartbeatToken, !token.isEmpty {
                self.startHeartbeat(keyId: keyId, token: token, clientVersion: heartbeatClientVersion)
            } else {
                os_log("No heartbeat credentials in provider config — extension heartbeat disabled",
                       log: self.log, type: .info)
            }
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        // %ld, not %d: `reason.rawValue` is a 64-bit Int and os_log's Swift
        // overlay encodes it as 8 bytes — %d would print a garbage value.
        os_log("Stopping tunnel, reason: %{public}ld", log: log, type: .info, reason.rawValue)
        // Stopped from outside the app, the on-demand rule may have changed
        // too, and the app may not run to read it. Read once, before the change.
        let mark = TunnelBreakerStore.shared.onDemandMark
        if let after = mark.afterStop(reason: reason.rawValue, endedItself: endedItself) {
            TunnelBreakerStore.shared.setOnDemandMark(after)
        }
        // finding #2: tear the heartbeat down first so no request outlives the
        // tunnel (and so a cancelTunnelWithError re-entry can't double-start).
        stopHeartbeat()
        pathMonitor?.cancel()
        pathMonitor = nil
        tunnelStartedAt = nil
        adapter.stop { [weak self] error in
            if let error {
                // %{private}@ — same WireGuardAdapterError family as the start
                // path; its cases can carry the endpoint.
                os_log("Adapter stop failed: %{private}@",
                       log: self?.log ?? .default, type: .error,
                       String(describing: error))
            }
            completionHandler()
        }
    }

    /// Called by NetworkExtension when the device wakes from sleep.
    /// WireGuardKit's adapter has its own internal `NWPathMonitor` so it
    /// will already have noticed the path change — we just nudge it to
    /// re-resolve the endpoint DNS in case the upstream IP rotated while
    /// we were asleep (e.g. roaming Wi-Fi → 5G across CGNAT boundaries).
    override func wake() {
        os_log("wake() — prompting adapter to re-validate path",
               log: log, type: .info)
        adapter.getRuntimeConfiguration { [weak self] _ in
            // The act of pulling runtime config triggers wg-go's path
            // re-evaluation; nothing else needed.
            _ = self
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Keep the tunnel alive while the device is idle; wg-go is
        // configured with PersistentKeepalive=25 to keep the NAT pinhole
        // open. We just acknowledge the call.
        completionHandler()
    }

    /// IPC from the host app. Supported commands:
    ///   "stats" → JSON `{ "rx": <bytes>, "tx": <bytes> }`
    ///   "ping"  → JSON `{ "ok": true }`
    ///   "answers" → JSON `{ "answers": Bool }` (`TunnelQuestion`)
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let command = String(data: messageData, encoding: .utf8) else {
            completionHandler?(nil)
            return
        }
        // REBUILD (Mobile-Client #159): JSON commands. `reconfigure` is the only
        // one today; the plain-string commands below are unchanged.
        if command.hasPrefix("{") {
            reconfigure(messageData, completionHandler: completionHandler)
            return
        }
        switch command {
        case "stats":
            adapter.getRuntimeConfiguration { [weak self] config in
                guard let config else {
                    completionHandler?(self?.encodeStats(rx: 0, tx: 0))
                    return
                }
                let (rx, tx) = self?.parseTransferStats(uapiConfig: config) ?? (0, 0)
                completionHandler?(self?.encodeStats(rx: rx, tx: tx))
            }
        case "ping":
            completionHandler?(#"{"ok":true}"#.data(using: .utf8))
        case TunnelQuestion.message:
            adapter.getRuntimeConfiguration { [weak self] uapi in
                completionHandler?(TunnelQuestion.reply(self?.tunnelAnswers(uapi) ?? false))
            }
        default:
            completionHandler?(nil)
        }
    }

    // MARK: - Live rebuild (Mobile-Client #159)

    /// Swap the peer on the RUNNING tunnel.
    ///
    /// `WireGuardAdapter.update` (vendored WireGuardAdapter.swift:241) re-applies
    /// the network settings and `wgSetConfig`s the new peer on the existing utun
    /// with `replace_peers=true` (PacketTunnelSettingsGenerator.swift:51),
    /// flipping `reasserting` true→false so the host sees .reasserting →
    /// .connected. The interface — and therefore `includeAllNetworks` — never
    /// drops. Secrets are re-read from the shared keychain by ref exactly as in
    /// `startTunnel`; the material never rides the IPC message. On success the
    /// heartbeat is re-targeted at the new keyId, the breaker identity at the
    /// new node, and the liveness grace restarts for the new peer. Replies
    /// `{"ok":Bool,"error"?:String}`; on failure the previous configuration is
    /// still what the adapter runs and the host restores its snapshot.
    private func reconfigure(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        func reply(_ ok: Bool, _ error: String? = nil) {
            var body: [String: Any] = ["ok": ok]
            if let error { body["error"] = error }
            completionHandler?(try? JSONSerialization.data(withJSONObject: body))
        }
        guard let message = (try? JSONSerialization.jsonObject(with: messageData)) as? [String: Any],
              message["cmd"] as? String == "reconfigure",
              let sentConfig = message["wg-config"] as? String, !sentConfig.isEmpty else {
            reply(false, "bad reconfigure message")
            return
        }
        // LIVE-PORT53, as in startTunnel: a restore can send back a snapshot
        // of a profile an older build wrote, with its retired port.
        let configString = WireGuardPort.dialableConfig(sentConfig, providerConfiguration: message)
        let privateKeyRef = (message["wg-private-key-ref"] as? String) ?? "wg_private_key"
        let presharedKeyRef = (message["wg-preshared-key-ref"] as? String) ?? ""
        guard let privateKey = readSharedKeychain(account: privateKeyRef), !privateKey.isEmpty else {
            reply(false, "private key missing from shared keychain")
            return
        }
        // Same fail-closed rule as startTunnel: a non-empty ref means the host
        // wrote a PSK and the server expects it — never build without it.
        var presharedKey: String?
        if !presharedKeyRef.isEmpty {
            guard let psk = readSharedKeychain(account: presharedKeyRef), !psk.isEmpty else {
                reply(false, "preshared key missing from shared keychain")
                return
            }
            presharedKey = psk
        }
        let tunnelConfiguration: TunnelConfiguration
        do {
            tunnelConfiguration = try TunnelConfiguration(
                fromWgQuickConfig: injectSecrets(into: configString, privateKey: privateKey, presharedKey: presharedKey),
                called: "birdo"
            )
        } catch {
            // Discriminant only — a parse error can carry the offending line.
            reply(false, "config parse failed: \(Self.errorDiscriminant(error))")
            return
        }
        // Exactly ONE peer, always. `replace_peers=true` is emitted only for a
        // non-empty peer list (vendored PacketTunnelSettingsGenerator.swift:51):
        // a config with none would leave the OLD peer installed under a new
        // interface config while this reply said ok, and two would hold two
        // peers on one utun. The host builds exactly one [Peer]; hold it to that.
        guard tunnelConfiguration.peers.count == 1 else {
            reply(false, "config must carry exactly one peer, got \(tunnelConfiguration.peers.count)")
            return
        }
        let keyId = ((message["hb-key-id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let token = resolveHeartbeatToken(
            ref: message["hb-access-token-ref"] as? String,
            legacy: message["hb-access-token"] as? String
        ) ?? ""
        let rawVersion = message["hb-client-version"] as? String
        let clientVersion = (rawVersion?.isEmpty == false) ? rawVersion! : "0.0.0-unknown"
        let rawServer = message["server"] as? String
        let breakerNode = (rawServer?.isEmpty == false) ? rawServer! : "unknown"
        let multiHop = TunnelHeartbeatPolicy.multiHop(message[TunnelHeartbeatPolicy.multiHopKey])

        os_log("Reconfiguring tunnel in place", log: log, type: .info)
        adapter.update(tunnelConfiguration: tunnelConfiguration) { [weak self] error in
            guard let self else {
                reply(false, "provider deallocated")
                return
            }
            if let error {
                // %{private}@ — the adapter error family can carry the endpoint.
                os_log("Adapter update failed: %{private}@", log: self.log, type: .error,
                       String(describing: error))
                reply(false, "adapter update failed: \(Self.errorDiscriminant(error))")
                return
            }
            // The new peer starts its own liveness clock and its own heartbeat.
            self.stopHeartbeat()
            self.tunnelStartedAt = Date()
            self.chargeLatch.reset()
            self.breakerNodeId = breakerNode
            self.heartbeatMultiHop = multiHop
            self.heartbeatKeyIdInUse = keyId
            if !keyId.isEmpty, !token.isEmpty {
                self.startHeartbeat(keyId: keyId, token: token, clientVersion: clientVersion)
            } else {
                os_log("No heartbeat credentials in reconfigure — extension heartbeat disabled",
                       log: self.log, type: .info)
            }
            os_log("Tunnel reconfigured in place", log: self.log, type: .info)
            reply(true)
        }
    }

    // MARK: - Heartbeat policy (MR-2524)

    /// What one heartbeat reply about `keyId` does: the HOST's decision
    /// (`HeartbeatPolicy`, HeartbeatWire.swift, compiled into this target as it
    /// is), carried out as far as an extension can (`TunnelHeartbeatPolicy`).
    ///
    /// - keep (a live key, the Free grace window): nothing changes.
    /// - a rebuild (reaped) or a move (a drained or deleted server): only the
    ///   host can mint the new key. The tunnel is left exactly as it is and the
    ///   verdict is handed to the host (`HeartbeatHandOff`), which carries it
    ///   out on its next run as its own beat would have, the move under the
    ///   owner's rule for the pick. Nothing is cancelled, so with the kill
    ///   switch on nothing leaves outside the tunnel meanwhile, and the
    ///   data-plane check stays the backstop for a key the node has dropped.
    /// - an ending (revoked, evicted, the Free allowance, a Multi-Hop node gone,
    ///   a second reap inside the rebuild window): stop as before, through the
    ///   breaker's `revoked` budget, so it can never become a re-dial loop. The
    ///   ending is handed over first, so the host says its sentence (and offers
    ///   the plans for the allowance) instead of the trip's generic one.
    ///
    /// A reply that lands after its beat was cancelled, or about a key the
    /// tunnel no longer rides (a reconfigure swapped the peer), is dropped
    /// under the lock (review F5), as the host drops a reply about a replaced
    /// key. The reap clock is the key's last good beat as ANY instance heard it
    /// (the shared record, review F2), and an inferred ending never replaces a
    /// rebuild or a move already handed over for the same key.
    /// Logs name the verdict only: no key, no server, no account.
    ///
    /// MR-1623 (#605 review MEDIUM-2): the dead-tunnel probe's reply comes
    /// through here too, so it is judged and carried out exactly as the beat's.
    /// `handled` reports what was done, for the probe: nothing reported means
    /// the reply was dropped.
    private func actOnHeartbeat(_ reply: HeartbeatResult, keyId: String,
                                handled: (DeadTunnelProbe.Handling) -> Void = { _ in }) {
        // Keychain reads outside the lock.
        let store = TunnelBreakerStore.shared
        let sharedLastOk = store.heartbeatLastOk(for: keyId)
        let pending = store.heartbeatHandOff.flatMap { $0.keyId == keyId ? $0.verdict : nil }
        let now = Date()
        heartbeatLock.lock()
        guard !Task.isCancelled, _heartbeatKeyIdInUse == keyId else {
            heartbeatLock.unlock()
            return
        }
        let action = _heartbeatState.decide(reply, keyId: keyId, multiHop: _heartbeatMultiHop,
                                            startedAt: _tunnelStartedAt ?? now, now: now,
                                            sharedLastOk: sharedLastOk, pending: pending)
        let okToShare = _heartbeatState.okToShare
        if let okToShare { _heartbeatState.markShared(okToShare) }
        heartbeatLock.unlock()
        if let okToShare { store.setHeartbeatLastOk(okToShare, keyId: keyId) }
        // nil: the server already settled this key, and it was acted on then.
        guard let action else {
            handled(.settled)
            return
        }
        switch action {
        case .keep:
            handled(.acted(action))
            return
        case .leaveToHost(let verdict):
            TunnelBreakerStore.shared.setHeartbeatHandOff(
                HeartbeatHandOff(keyId: keyId, verdict: verdict, decidedAt: now.timeIntervalSince1970))
            os_log("Heartbeat: %{public}@ left to the app, the tunnel stays up",
                   log: log, type: .info, verdict.rawValue)
            handled(.acted(action))
        case .stop(let verdict):
            TunnelBreakerStore.shared.setHeartbeatHandOff(
                HeartbeatHandOff(keyId: keyId, verdict: verdict, decidedAt: now.timeIntervalSince1970))
            os_log("Heartbeat: the server ended this session (%{public}@)",
                   log: log, type: .info, verdict.rawValue)
            // Tearing down here (rather than silently) is the whole point: an
            // ended peer must stop routing so the device isn't left blackholing
            // traffic into a peer the server already deleted. Routed through the
            // breaker so it can never become an unbounded teardown ↔
            // on-demand-re-dial loop — see `handleDataPlaneFailure`. Checked
            // once more right before (review F5): a swap since the decision
            // put a new peer on this tunnel, and that one is not ended.
            guard heartbeatStillBeats(keyId) else { return }
            handleDataPlaneFailure(.revoked, error: TunnelError.connectionRevoked)
            handled(.acted(action))
        }
    }

    /// The beat for `keyId` is still the current one: not cancelled, and the
    /// tunnel still rides that key (review F5).
    private func heartbeatStillBeats(_ keyId: String) -> Bool {
        heartbeatLock.lock()
        defer { heartbeatLock.unlock() }
        return !Task.isCancelled && _heartbeatKeyIdInUse == keyId
    }

    // MARK: - Heartbeat (finding #2)

    /// Start the 30 s liveness loop. Mirrors the host `APIClient.heartbeat`
    /// request exactly: `POST https://api.birdo.app/vpn/heartbeat/{keyId}` with
    /// `Authorization: Bearer <token>` + `X-Desktop-Client` (`ClientIdentity`). The
    /// backend answers `{ valid, serverOnline, reason?, ... }`, judged by the
    /// host's own policy (`actOnHeartbeat`, MR-2524): a rebuild or a move is
    /// left to the host with the tunnel untouched, and an ending tears it down
    /// so a dead peer stops blackholing traffic even while the host app is
    /// suspended. Transport failures and a stale-token 401 are IGNORED — a
    /// missed heartbeat or an expired token must never kill a live tunnel.
    ///
    /// The beat goes outside the tunnel, so it is answered on a dead tunnel
    /// too: its answer proves the key, never the data plane. A tunnel that
    /// carries nothing is found by the dead-tunnel check below (MR-1622), with
    /// its dead-key probe (MR-1623).
    private func startHeartbeat(keyId: String, token: String, clientVersion: String) {
        heartbeatLock.lock()
        heartbeatTask?.cancel()
        _heldTunnel = nil
        _heartbeatCredentials = HeartbeatCredentials(keyId: keyId, token: token, clientVersion: clientVersion)
        // MR-1622: the loop ticks at the liveness cadence (10 s, Android's
        // `TunnelMonitor.CHECK_INTERVAL_MS`); the network heartbeat still goes
        // out every `heartbeatInterval` (30 s), i.e. every third tick.
        let tick = DeadTunnelDetector.checkInterval
        let beatEvery = max(1, Int((Self.heartbeatInterval / tick).rounded()))
        heartbeatTask = Task { [weak self] in
            // MR-2831 (#710's review, LOW-3): the beat runs beside this loop, never
            // awaited by it, one at a time (`HeartbeatSingleFlight`). On a
            // network that does not answer, a beat runs to its 20 s timeout,
            // and awaiting it held the liveness sample below back by those
            // 20 s. A beat still running when the next is due is skipped. The
            // loop's cancellation cancels the beat in flight at once, so a
            // reply that lands later is still dropped (review F5).
            let beats = HeartbeatSingleFlight()
            await withTaskCancellationHandler {
                // Fresh per start: a swapped peer or a new session starts with no
                // previous reading, so a stale rx/tx baseline can never misjudge it.
                var liveness = DeadTunnelDetector.Liveness()
                var retries = TunnelRetryBudget()
                var ticks = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                    if Task.isCancelled { return }
                    guard let self else { return }
                    ticks += 1
                    // Data-plane liveness FIRST, and independently of the network
                    // heartbeat below. The heartbeat cannot detect a dead tunnel: its
                    // request goes outside the tunnel, so a dead one answers it as well.
                    // Battery: while the tunnel is idle one read every third tick
                    // (30 s) is enough; traffic flowing keeps the 10 s cadence,
                    // and so does the wait for a handshake after a return.
                    if !liveness.busy && !self.awaitsHandshake() && ticks % 3 != 0 && liveness.rx >= 0 {
                        if ticks % beatEvery == 0 {
                            self.launchHeartbeat(beats, keyId: keyId, token: token, clientVersion: clientVersion)
                        }
                        continue
                    }
                    await self.checkDataPlaneLiveness(&liveness, retries: &retries, keyId: keyId,
                                                      token: token, clientVersion: clientVersion)
                    if Task.isCancelled { return }
                    if ticks % beatEvery == 0 {
                        self.launchHeartbeat(beats, keyId: keyId, token: token, clientVersion: clientVersion)
                    }
                }
            } onCancel: {
                beats.cancel()
            }
            // The loop also ends when the provider is gone.
            beats.cancel()
        }
        heartbeatLock.unlock()
    }

    /// MR-2831: one beat, started beside the liveness loop in `beats`, which
    /// skips it while the previous one is still running.
    private func launchHeartbeat(_ beats: HeartbeatSingleFlight, keyId: String, token: String,
                                 clientVersion: String) {
        beats.launch { [weak self] in
            await self?.sendHeartbeat(keyId: keyId, token: token, clientVersion: clientVersion)
        }
    }

    private func stopHeartbeat() {
        heartbeatLock.lock()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        _heartbeatCredentials = nil
        _heldTunnel = nil
        heartbeatLock.unlock()
    }

    /// One heartbeat round-trip, its reply judged by `actOnHeartbeat`. Anything
    /// else (network error, 401 from a stale token, 5xx, decode surprise) is
    /// logged and swallowed so the tunnel survives.
    private func sendHeartbeat(keyId: String, token: String, clientVersion: String) async {
        guard let request = makeHeartbeatRequest(keyId: keyId, token: token,
                                                 clientVersion: clientVersion, timeout: nil) else {
            return
        }

        let result: Result<(Data, URLResponse), Error>
        do {
            // As in 1.4.40, outside the tunnel. The way through it
            // (`heartbeatTransport`, MR-953 F1) waits for its device run.
            result = .success(try await deadKeyProbeSession.data(for: request))
        } catch {
            result = .failure(error)
        }
        // MR-2832 (#710's review, LOW-4): what the result means is
        // HeartbeatBeatOutcome's (HeartbeatBeat.swift, Foundation-only), run
        // once per class by HeartbeatBeatTests. Only a 2xx HeartbeatResult is
        // judged; everything else is logged and ignored.
        switch HeartbeatBeatOutcome.of(result) {
        case .judge(let reply):
            // MR-2524: the host's HeartbeatResult and decoder, so the two read
            // every reply alike: an absent `valid` is valid, and a surprise in
            // an additive field never fails the reply.
            actOnHeartbeat(reply, keyId: keyId)
        case .skipped:
            // MR-953 F1: only the way through the tunnel ends like this: no way
            // in, and nothing is sent around the tunnel instead.
            os_log("Heartbeat skipped: no route into the tunnel", log: log, type: .info)
        case .transportFailed(let cause):
            // Transient transport failure — NEVER tear down over a missed beat.
            // #710's review, LOW-1: say why, by the case's name only. The enum is
            // payload-free (CaseIterable keeps it so), and anything else is
            // "unclassified", never its own description.
            os_log("Heartbeat transport failure (ignored): %{public}@", log: log, type: .info, cause)
        case .ignoredStatus(let status):
            // A stale/expired token surfaces as 401 here (the extension cannot
            // refresh tokens — it has no refresh token). Do NOT tear down: the host
            // app passes a fresh token on the next connect, and the kernel tunnel's
            // PersistentKeepalive keeps handshaking so the backend's handshake-age
            // check keeps the peer alive. Only a reply that ENDS the session tears down.
            os_log("Heartbeat HTTP %{public}ld (ignored)", log: log, type: .info, status)
        case .unreadable:
            // Fail OPEN on any decode surprise: an absent/garbled `valid` must never
            // kill a live tunnel (matches the host HeartbeatResult default).
            return
        }
    }

    /// The heartbeat request, shared by the periodic beat and the MR-1623 probe
    /// so the two can never disagree about what the server is asked.
    private func makeHeartbeatRequest(keyId: String, token: String, clientVersion: String,
                                      timeout: TimeInterval?) -> URLRequest? {
        guard let encodedKeyId = keyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "/vpn/heartbeat/\(encodedKeyId)", relativeTo: Self.apiBaseURL),
              url.scheme?.lowercased() == "https" else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Same pair as the host APIClient (ClientIdentity): a Mac names itself.
        request.setValue(ClientIdentity.clientHeaderValue, forHTTPHeaderField: "X-Desktop-Client")
        request.setValue(ClientIdentity.userAgent(version: clientVersion), forHTTPHeaderField: "User-Agent")
        return request
    }

    /// MR-1623: ask the server about the key the tunnel rides, the moment it is
    /// judged dead. Best-effort, bounded by `DeadTunnelProbe.timeout`,
    /// fail-open: nil when there is no usable reply. Read exactly as the beat
    /// reads its own (review MEDIUM-2): the host's `HeartbeatResult` and decoder.
    ///
    /// It goes OUTSIDE the tunnel, on purpose: the owner's decision of
    /// 2026-12-05 (MR-2339, option (a)) keeps it on `deadKeyProbeSession`,
    /// whichever way the 30 s beat goes (`sendHeartbeat`). NetworkExtension
    /// routes a packet tunnel provider's own connections outside its tunnel
    /// (that is how wg-go's UDP socket here reaches the relay at all). So it is
    /// answered on a dead tunnel too, and its answer proves the key, never the
    /// data plane (`DeadTunnelProbe.decision`).
    ///
    /// The send below is the probe's ONE switch point. Moving the probe into
    /// the tunnel (option (b)) is that line, `heartbeatTransport.send(request)`,
    /// and DeadTunnelWiringTests then asks for `DeadTunnelProbe.decision` to be
    /// revisited: through the tunnel, a dead tunnel never answers.
    private func probeDeadKey(keyId: String, token: String, clientVersion: String) async -> HeartbeatResult? {
        guard let request = makeHeartbeatRequest(keyId: keyId, token: token,
                                                 clientVersion: clientVersion,
                                                 timeout: DeadTunnelProbe.timeout) else {
            return nil
        }
        do {
            let (data, response) = try await deadKeyProbeSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try? JSONDecoder().decode(HeartbeatResult.self, from: data)
        } catch {
            return nil
        }
    }

    // MARK: - Circuit breaker (P1-ios-redial-loop-blackhole)

    /// Single exit for every EXTENSION-INITIATED teardown, so the re-dial budget
    /// is enforced in one place.
    ///
    /// ## The interaction this is built around
    ///
    /// The extension cannot disarm the on-demand rule — `NETunnelProviderManager`
    /// preferences are host-app API and the appex has no access to them. So
    /// `cancelTunnelWithError` from here is not "stop"; with a rule armed it is
    /// "stop, and be restarted immediately". That is the loop: liveness kills the
    /// tunnel, on-demand revives it, WireGuardKit brings the interface up against
    /// a peer that will never answer, liveness kills it again — with
    /// `includeAllNetworks` blackholing every packet in between, and the host app
    /// suspended so nothing in-app is counting.
    ///
    /// ## What this does instead
    ///
    /// Under budget → cancel exactly as before. A bounded re-dial is a genuine
    /// recovery for a NAT rebind or a node restart, and removing it would trade
    /// this bug for a worse one.
    ///
    /// Over budget → the breaker trips, and the response depends on whether the
    /// host has an on-demand rule armed (mirrored into the shared keychain by
    /// `VPNManager`, because the appex cannot read the real flag):
    ///
    ///   * **not armed** → `cancelTunnelWithError`. Nothing re-dials, the tunnel
    ///     stays down, and traffic immediately flows on the physical interface.
    ///     A complete, unattended fail-open with no user action at all, so the
    ///     user is told (`endTunnel`), and a tunnel that had worked has asked
    ///     its server again first (`TunnelRetry`).
    ///   * **armed** → do NOT cancel. Cancelling is precisely what feeds the
    ///     loop. Hold the (dead) tunnel in place, stop the heartbeat/liveness
    ///     loop, and leave the tripped record for the host. The held tunnel is
    ///     still watched, and taken back once it has carried traffic again
    ///     (`watchHeldTunnel`). Holding is not
    ///     "worse than cancelling": under `includeAllNetworks` both states drop
    ///     every packet, but holding stops the thrash, stops the server-side
    ///     peer churn, and — crucially — leaves `NEVPNStatus == .connected` so
    ///     the host app can tear it down cleanly the moment it runs.
    ///     `VpnViewModel.checkCircuitBreaker()` then disarms on-demand, clears
    ///     `includeAllNetworks` and stops the tunnel: THAT is the fail-open, and
    ///     it fires on app foreground, on the 30 s host heartbeat and on launch.
    ///     The same while nobody knows whether one is (`OnDemandMark.unsure`).
    ///
    /// The escape hatch never depends on this code being right: the host clears
    /// the breaker on every user-initiated connect, and the trip lapses after
    /// `TunnelCircuitBreaker.tripCooldown` on its own.
    ///
    /// - Parameter handshake: WireGuard's last handshake when the tunnel was
    ///   judged dead (`HeldTunnel.handshake`), nil without one.
    private func handleDataPlaneFailure(_ kind: TunnelFailureKind, error: Error, handshake: String? = nil) {
        // MR-2342: the first charge of this session decided (a cancel, or a
        // hold with the heartbeat stopped). A later one is the same dead tunnel
        // reported again, e.g. a held tunnel whose resume then ran out of
        // retries, and must not spend a re-dial that never happened.
        guard let record = chargeBreaker(kind, nodeId: breakerNodeId) else { return }
        let store = TunnelBreakerStore.shared
        let tripped = TunnelCircuitBreaker.isTripped(record, now: Date())

        os_log("Data-plane failure (%{public}@) #%{public}ld — tripped=%{public}@ onDemand=%{public}@",
               log: log, type: .error,
               kind.rawValue, record.consecutiveFailures,
               tripped ? "yes" : "no", String(describing: store.onDemandMark))

        guard tripped else {
            endTunnel(error)
            return
        }

        // Stop probing: the verdict is in, and further polls would only append
        // failures to a record that is already tripped.
        let credentials = heartbeatCredentials()
        stopHeartbeat()

        if store.onDemandMark.holdsTheTunnel {
            os_log("Circuit breaker tripped with on-demand armed — holding the tunnel instead of re-dialling. Open Birdo to restore traffic.",
                   log: log, type: .error)
            // Deliberately NO cancelTunnelWithError here. See the doc comment.
            // A session the server ended has no key to come back with.
            // The trip as it is stored: that is what clears it again.
            watchHeldTunnel(after: store.record ?? record, handshake: handshake,
                            with: kind == .revoked ? nil : credentials)
        } else {
            os_log("Circuit breaker tripped; no on-demand rule armed — stopping for good, traffic falls back to the physical interface",
                   log: log, type: .error)
            endTunnel(TunnelError.circuitBreakerTripped)
        }
    }

    // MARK: - A tunnel the breaker holds

    private func heartbeatCredentials() -> HeartbeatCredentials? {
        heartbeatLock.lock()
        defer { heartbeatLock.unlock() }
        return _heartbeatCredentials
    }

    /// Look at the held tunnel every 10 s until it is back (`HeldTunnel`), or
    /// the session stops, or a reconfigure starts a new one. It takes the
    /// heartbeat's place (`heartbeatTask`), so whatever stops the one stops the
    /// other. Nothing here cancels the tunnel, dials it or touches its routes:
    /// the kill switch stays as it is. Without credentials nobody could ask
    /// the server, so the tunnel is held and not watched.
    private func watchHeldTunnel(after trip: TunnelBreakerRecord, handshake: String?,
                                 with credentials: HeartbeatCredentials?) {
        guard let sessionStartedAt = tunnelStartedAt else { return }
        heartbeatLock.lock()
        defer { heartbeatLock.unlock() }
        _heldTunnel = HeldTunnel(handshake: handshake, isWatched: credentials != nil)
        guard let credentials else { return }
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            let beats = HeartbeatSingleFlight()
            await withTaskCancellationHandler {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(DeadTunnelDetector.checkInterval * 1_000_000_000))
                    guard let self, !Task.isCancelled, self.tunnelStartedAt == sessionStartedAt else { return }
                    let uapi = await self.runtimeConfiguration()
                    if Task.isCancelled { return }
                    switch self.lookAtHeldTunnel(uapi, keyId: credentials.keyId) {
                    case .wait:
                        break
                    case .checkIn:
                        self.launchHeartbeat(beats, keyId: credentials.keyId, token: credentials.token,
                                             clientVersion: credentials.clientVersion)
                    case .recovered:
                        self.takeBackHeldTunnel(after: trip, with: credentials)
                        return
                    case .over:
                        return
                    }
                }
            } onCancel: {
                beats.cancel()
            }
            beats.cancel()
        }
    }

    private func lookAtHeldTunnel(_ uapi: String?, keyId: String) -> HeldTunnel.Step {
        heartbeatLock.lock()
        defer { heartbeatLock.unlock() }
        return _heldTunnel?.look(uapi, keyIsSettled: _heartbeatState.settled && _heartbeatState.keyId == keyId) ?? .over
    }

    /// The held tunnel carries traffic again: the trip is over, the session
    /// has its one charge back, and the usual heartbeat and liveness check run
    /// again. A failure from now on is a new one.
    private func takeBackHeldTunnel(after trip: TunnelBreakerRecord, with credentials: HeartbeatCredentials) {
        TunnelBreakerStore.shared.clearHeldTrip(trip)
        noteHandshakeSeen()
        chargeLatch.reset()
        os_log("The held tunnel carries traffic again; trip cleared", log: log, type: .info)
        startHeartbeat(keyId: credentials.keyId, token: credentials.token, clientVersion: credentials.clientVersion)
    }

    /// The app's question before it stops this tunnel because of a trip. A
    /// held tunnel answers by its own rule; any other by having a handshake.
    private func tunnelAnswers(_ uapi: String?) -> Bool {
        heartbeatLock.lock()
        defer { heartbeatLock.unlock() }
        if let held = _heldTunnel { return held.answers(uapi) }
        return uapi.flatMap(HeldTunnel.handshake(in:)) != nil
    }

    /// The breaker's one charge site (MR-2342; MR-2829 adds the start).
    /// Claims the session's one charge first: a later report of the same dead
    /// tunnel returns nil and spends nothing. Otherwise charges `kind` to
    /// `nodeId` and returns the record that leaves.
    private func chargeBreaker(_ kind: TunnelFailureKind, nodeId: String) -> TunnelBreakerRecord? {
        guard chargeLatch.claim() else {
            os_log("Data-plane failure (%{public}@) after this session was charged; not charged again",
                   log: log, type: .info, kind.rawValue)
            return nil
        }
        return TunnelBreakerStore.shared.recordFailure(kind, nodeId: nodeId)
    }

    /// MR-2829: a start that failed because the system never answered the
    /// tunnel's network settings (local WireGuardKit patch 5: two requests of
    /// 5 s) is charged to the breaker like a dead tunnel, as
    /// `TunnelStartCharge.settingsTimedOut`, to `nodeId`, the node the start
    /// dialled (`breakerNodeId` is only set once a tunnel is up). Returns
    /// whether that charge tripped the breaker. Any other start failure is not
    /// charged and returns false. See `TunnelStartCharge` for the kind and for
    /// why a start that trips is not held.
    private func chargeStartFailure(_ error: WireGuardAdapterError, nodeId: String) -> Bool {
        guard case .setNetworkSettings(let failure) = error, failure is TunnelSettingsApplyTimedOut,
              let record = chargeBreaker(TunnelStartCharge.settingsTimedOut, nodeId: nodeId) else {
            return false
        }
        os_log("Start failed: the system did not apply the tunnel's settings — charged #%{public}ld",
               log: log, type: .error, record.consecutiveFailures)
        return TunnelCircuitBreaker.isTripped(record, now: Date())
    }

    /// MR-2829 review (BLOCKER): spend a trip an earlier session left, once
    /// this session proves a handshake.
    ///
    /// A start that trips the breaker is not held, so on-demand keeps
    /// re-dialling, and a later re-dial can come up and work. The host fails
    /// open on ANY record that carries a trip, current or lapsed
    /// (`VpnViewModel.checkCircuitBreaker`, on launch, on foreground, on every
    /// status change and on its tick): it would stop this working tunnel and
    /// turn the kill switch off, had it not asked this extension first
    /// (`TunnelQuestion`). So while the stored record carries a trip,
    /// this session reads its own runtime every 2 s, for as long as the
    /// liveness check waits for a first handshake
    /// (`DeadTunnelDetector.neverHandshookIsDead`: time offline does not
    /// count, so a handshake after the network came back still spends it),
    /// and on the first handshake clears the record if
    /// `TunnelCircuitBreaker.handshakeSpendsTrip` says the trip is spent. The
    /// runtime is this session's own (a start brings up a fresh backend), so
    /// any handshake it reports is this session's. Stops when the session stops
    /// or a reconfigure starts a new one. No trip stored, nothing runs.
    private func spendAnEarlierTripOnHandshake(sessionStartedAt: Date) {
        guard TunnelBreakerStore.shared.record?.trippedAt != nil else { return }
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled, self.tunnelStartedAt == sessionStartedAt else { return }
                guard !DeadTunnelDetector.neverHandshookIsDead(
                    startedFor: Date().timeIntervalSince(sessionStartedAt),
                    onlineWithoutHandshake: self.onlineWithoutHandshake()) else { return }
                let uapi: String? = await withCheckedContinuation { continuation in
                    self.adapter.getRuntimeConfiguration { config in
                        continuation.resume(returning: config)
                    }
                }
                guard let uapi,
                      DeadTunnelDetector.parseSample(uapi: uapi, nowEpoch: Date().timeIntervalSince1970).handshakeAge != nil else {
                    continue
                }
                if TunnelBreakerStore.shared.clearTripSpent(sessionStartedAt: sessionStartedAt) {
                    os_log("A handshake on this session spent the breaker's earlier trip; record cleared",
                           log: self.log, type: .info)
                }
                return
            }
        }
    }

    /// The one place this extension cancels its own tunnel. With an on-demand
    /// rule armed iOS dials again at once. Without one this is the end of the
    /// VPN and the phone goes on without it, so the user gets a notification
    /// first; the cancel waits at most `TunnelEndNotice.postTimeout` for it.
    private func endTunnel(_ error: Error) {
        endedItself = true
        guard TunnelEndNotice.isDue(onDemandArmed: TunnelBreakerStore.shared.onDemandArmed) else {
            cancelTunnelWithError(error)
            return
        }
        TunnelEndNotifier.post { [weak self] in self?.cancelTunnelWithError(error) }
    }

    /// MR-953 F4: the adapter could not resume after a network change.
    ///
    /// On iOS WireGuardKit turns WireGuard off while the device is offline and
    /// re-applies the tunnel's network settings when a path comes back. When
    /// the system does not apply them the adapter stays paused (it never
    /// starts WireGuard on settings that were not applied), retries on a timer
    /// (TunnelResumeWatchdog) and then calls this. Before, nothing noticed: a
    /// paused adapter has no runtime configuration, so `checkDataPlaneLiveness`
    /// returned early on every tick while the system said connected and the
    /// device had no connectivity at all.
    ///
    /// It is a dead data plane like any other, so it goes through the breaker:
    /// a bounded re-dial (a fresh start applies the settings anew), then the
    /// breaker's own fail-open. `.diedAfterHandshake` is its class: the tunnel
    /// worked until the network changed under it.
    ///
    /// While nobody knows whether iOS would dial again (`OnDemandMark.unsure`)
    /// the tunnel is not cancelled: it stays, paused and with its block. The
    /// adapter tries again when the network changes, and `checkDataPlaneLiveness`
    /// comes back here once the app has read the rule.
    ///
    /// Called on the adapter's work queue. The teardown is moved off it,
    /// because stopping the tunnel needs that queue.
    private func handleResumeExhausted() {
        resumeGaveUp = TunnelBreakerStore.shared.onDemandMark == .unsure
        guard !resumeGaveUp else {
            os_log("Tunnel could not resume after a network change; it stays, the on-demand rule is not known",
                   log: log, type: .error)
            return
        }
        os_log("Tunnel could not resume after a network change; treating the data plane as dead",
               log: log, type: .error)
        Task { [weak self] in
            self?.handleDataPlaneFailure(.diedAfterHandshake, error: NSError(
                domain: "app.birdo.vpn.tunnel",
                code: -1002,
                userInfo: [NSLocalizedDescriptionKey: "The VPN connection could not resume after a network change."]
            ))
        }
    }

    // MARK: - Asking the server again (no on-demand rule)

    /// `TunnelRetry.run` on the real adapter and clock.
    private func askServerAgain() async -> TunnelRetry.Outcome {
        os_log("Dead tunnel and no on-demand rule: asking the server again in place", log: log, type: .info)
        let outcome = await TunnelRetry.run(
            redial: {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    self.adapter.redialPeers { continuation.resume(returning: $0) }
                }
            },
            answered: {
                guard let uapi = await self.runtimeConfiguration() else { return nil }
                // The attempt set the peers anew, so any handshake is its own.
                let sample = DeadTunnelDetector.parseSample(uapi: uapi, nowEpoch: Date().timeIntervalSince1970)
                return sample.handshakeAge != nil
            },
            pause: { seconds in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return !Task.isCancelled
            })
        os_log("Asked the server again: %{public}@", log: log, type: .info, String(describing: outcome))
        return outcome
    }

    /// One attempt that is not waited for: the looks that follow find its
    /// answer (`TunnelPatience`). False when no adapter is running.
    private func askServerOnce() async -> Bool {
        os_log("Dead tunnel, and the on-demand rule is not known: it stays, asking the server in place", log: log, type: .info)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            adapter.redialPeers { continuation.resume(returning: $0) }
        }
    }

    /// wg-go's own report (UAPI), nil while no backend runs.
    private func runtimeConfiguration() async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            adapter.getRuntimeConfiguration { config in
                continuation.resume(returning: config)
            }
        }
    }

    // MARK: - Helpers

    private func encodeStats(rx: Int64, tx: Int64) -> Data {
        let json = #"{"rx":\#(rx),"tx":\#(tx)}"#
        return json.data(using: .utf8) ?? Data()
    }

    /// Grace period after connecting before liveness is enforced, so the very
    /// first handshake has time to complete on a slow network.
    private static let livenessGrace: TimeInterval = 60

    /// Detect a tunnel that is up but carrying nothing, and tear it down so the
    /// on-demand rule can re-dial.
    ///
    /// On a server crash, a NAT rebind or blocked UDP, WireGuardKit keeps the
    /// utun interface up and `NEVPNStatus` stays `.connected`. With
    /// `AllowedIPs 0.0.0.0/0` the tunnel swallows every packet, so the device has
    /// no connectivity at all — and because the tunnel never disconnects, the
    /// on-demand rule never fires. The user sees "Connected" and a dead network,
    /// indefinitely, with no path to recovery except toggling the VPN by hand.
    ///
    /// Windows requires two independent death signals and Android watches
    /// handshake age; iOS had neither. Handshake age is the signal available here
    /// without new API, entitlements or background modes.
    private func checkDataPlaneLiveness(_ liveness: inout DeadTunnelDetector.Liveness,
                                        retries: inout TunnelRetryBudget,
                                        keyId: String, token: String,
                                        clientVersion: String) async {
        guard let connectedAt = tunnelStartedAt,
              Date().timeIntervalSince(connectedAt) > Self.livenessGrace else { return }

        guard let uapi = await runtimeConfiguration() else {
            // Paused, on a network that is there, since the adapter gave up:
            // a dead tunnel now that the app has read the rule.
            if resumeGaveUp, pathStableFor() > 0, TunnelBreakerStore.shared.onDemandMark != .unsure {
                handleResumeExhausted()
            }
            return
        }
        resumeGaveUp = false

        // MR-1622: the same two rules as Android's TunnelMonitor (see
        // DeadTunnelDetector) on a 10 s tick, instead of the single 180 s
        // handshake-age rule on a 30 s tick.
        let sample = DeadTunnelDetector.parseSample(uapi: uapi, nowEpoch: Date().timeIntervalSince1970)
        if sample.handshakeAge != nil { noteHandshakeSeen() }
        let (next, verdict) = DeadTunnelDetector.assess(
            prev: liveness, sample: sample,
            now: ProcessInfo.processInfo.systemUptime,
            wall: Date().timeIntervalSince1970,
            pathStableFor: pathStableFor())
        liveness = next

        // CLASSIFY, don't just count (P1 requirement 2). "Never handshaked" is
        // the tunnel that came up and never established -- re-dialling the same
        // endpoint is nearly worthless, so it gets a small budget and the user
        // is steered to a different location. It is only dead once the old
        // 180 s window has passed since the start (the host's handshake arm owns
        // the first seconds) and since the network came back, when WireGuard
        // starts anew. A handshake that existed and went quiet is the
        // NAT-rebind / node-restart shape, where re-dialling usually works.
        switch verdict {
        case .alive:
            retries.read(received: sample.rx, now: Date().timeIntervalSince1970)
            return
        case .skippedAfterSuspend:
            return
        case .neverHandshook:
            // Asked in place below, and not answered yet.
            if retries.patience.isAsking, TunnelBreakerStore.shared.onDemandMark == .unsure { break }
            guard DeadTunnelDetector.neverHandshookIsDead(
                startedFor: Date().timeIntervalSince(connectedAt),
                onlineWithoutHandshake: onlineWithoutHandshake()) else { return }
        case .unanswered, .stalled:
            break
        }

        // While nobody knows whether iOS would dial again, this tunnel is not
        // cancelled, and asked in place at growing intervals.
        let mark = TunnelBreakerStore.shared.onDemandMark
        if mark == .unsure, !retries.patience.isDue(now: Date().timeIntervalSince1970,
                                                    pathStableFor: pathStableFor()) { return }

        // MR-1623: before re-dialling, ask the server about the key. Its reply
        // goes through the beat's own path (review MEDIUM-2): an ending stops
        // the session there, through the breaker, and says which ending; a
        // reaped key or a drained server is handed to the host to rebuild or
        // move. Fail-open on no answer. The probe goes outside the tunnel, so
        // it is answered on a dead tunnel, and a live key does not prove the
        // data plane.
        let reply = await probeDeadKey(keyId: keyId, token: token, clientVersion: clientVersion)
        if Task.isCancelled { return }
        var handling: DeadTunnelProbe.Handling?
        if let reply {
            handling = .dropped
            actOnHeartbeat(reply, keyId: keyId) { handling = $0 }
        }
        let answer = DeadTunnelProbe.answer(reply: reply, handling: handling)
        let decision = DeadTunnelProbe.decision(verdict: verdict, answer: answer)
        os_log("Data plane dead: %{public}@, answer %{public}@, then %{public}@",
               log: log, type: .error,
               String(describing: verdict), String(describing: answer), String(describing: decision))
        if TunnelRetry.neverCancels(mark: mark, decision: decision) {
            if await askServerOnce() {
                retries.asked(now: Date().timeIntervalSince1970)
                // The handshake and the byte counters begin again with it.
                liveness = DeadTunnelDetector.Liveness()
            }
            return
        }
        // Without an on-demand rule a cancel is the END of the VPN, not a
        // re-dial: ask the server again in place first, the tunnel still up.
        if TunnelRetry.applies(onDemandArmed: TunnelBreakerStore.shared.onDemandArmed,
                               answer: answer, decision: decision),
           retries.admit(now: Date().timeIntervalSince1970) {
            let outcome = await askServerAgain()
            retries.ended(outcome, now: Date().timeIntervalSince1970)
            switch outcome {
            case .answered, .paused:
                // It works again, or there is nothing to judge. A fresh reading
                // either way: the byte counters began again with the attempt.
                liveness = DeadTunnelDetector.Liveness()
                return
            case .stopped:
                return
            case .silent:
                break
            }
        }
        // Tell the app: the host shows this as "Tunnel failed: <reason>".
        if let reason = DeadTunnelProbe.reason(for: answer) { recordFailure(reason) }
        let stopped = NSError(
            domain: "app.birdo.vpn.tunnel",
            code: -1001,
            userInfo: [NSLocalizedDescriptionKey: "The VPN connection stopped responding."]
        )
        switch decision {
        case .charge(let kind):
            handleDataPlaneFailure(kind, error: stopped, handshake: HeldTunnel.handshake(in: uapi))
        case .redialOnly:
            // Cancel WITHOUT recording: the on-demand rule re-dials, and this
            // can never trip the breaker. Without a rule this is the end, after
            // the server stayed silent through `TunnelRetry`.
            stopHeartbeat()
            endTunnel(stopped)
        case .keepWatching:
            // The tunnel stays; the FAST rule needs another 20 s of unanswered
            // sends before it asks again.
            liveness.unansweredSince = nil
        case .done:
            return
        }
    }

    // MARK: - Path stability (MR-1622)

    private let pathLock = NSLock()
    private var _pathSince: Date?
    private var _handshakeClock = HandshakeClock()
    private var pathMonitor: NWPathMonitor?

    /// Seconds the network path has been satisfied and unchanged (0 when down
    /// or not yet known). Read by the liveness loop.
    private func pathStableFor() -> TimeInterval {
        pathLock.lock(); defer { pathLock.unlock() }
        guard let since = _pathSince else { return 0 }
        return Date().timeIntervalSince(since)
    }

    private func noteHandshakeSeen() {
        pathLock.lock(); defer { pathLock.unlock() }
        _handshakeClock.handshakeSeen(now: ProcessInfo.processInfo.systemUptime)
    }

    private func onlineWithoutHandshake() -> TimeInterval {
        pathLock.lock(); defer { pathLock.unlock() }
        return _handshakeClock.onlineWithoutHandshake(now: ProcessInfo.processInfo.systemUptime)
    }

    private func awaitsHandshake() -> Bool {
        pathLock.lock(); defer { pathLock.unlock() }
        return _handshakeClock.awaitsHandshake
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        pathLock.lock()
        _handshakeClock = HandshakeClock()
        pathLock.unlock()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.pathLock.lock()
            // Any change restarts the clock; an unsatisfied path clears it.
            self._pathSince = path.status == .satisfied ? Date() : nil
            self._handshakeClock.network(up: path.status == .satisfied, now: ProcessInfo.processInfo.systemUptime)
            self.pathLock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "app.birdo.vpn.pathmonitor"))
        pathMonitor = monitor
    }

    /// Sum `rx_bytes=` / `tx_bytes=` lines from the wg-go UAPI dump.
    private func parseTransferStats(uapiConfig: String) -> (rx: Int64, tx: Int64) {
        var rx: Int64 = 0
        var tx: Int64 = 0
        // Saturating accumulation: clamp to Int64.max on overflow rather than
        // silently wrapping to a negative value (wraparound would corrupt the
        // monotonically-increasing stats reported to the host app).
        func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
            let (sum, overflow) = a.addingReportingOverflow(b)
            return overflow ? Int64.max : sum
        }
        for line in uapiConfig.split(separator: "\n") {
            if line.hasPrefix("rx_bytes=") {
                rx = saturatingAdd(rx, Int64(line.dropFirst("rx_bytes=".count)) ?? 0)
            } else if line.hasPrefix("tx_bytes=") {
                tx = saturatingAdd(tx, Int64(line.dropFirst("tx_bytes=".count)) ?? 0)
            }
        }
        return (rx, tx)
    }

    /// Build a wg-quick string by re-inserting the secrets pulled from the
    /// shared keychain. Idempotent: if the input already contains a
    /// `PrivateKey =` line we do not duplicate it.
    private func injectSecrets(into config: String, privateKey: String, presharedKey: String?) -> String {
        var lines = config.components(separatedBy: "\n")
        // Insert PrivateKey after the [Interface] header if not present.
        if !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("PrivateKey") }) {
            if let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[Interface]" }) {
                lines.insert("PrivateKey = \(privateKey)", at: idx + 1)
            }
        }
        // Insert PresharedKey after the [Peer] header if we have one and it isn't already present.
        if let psk = presharedKey, !psk.isEmpty,
           !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("PresharedKey") }) {
            if let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[Peer]" }) {
                lines.insert("PresharedKey = \(psk)", at: idx + 1)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Read a shared-keychain string by account, scoped to the
    /// `app.birdo.vpn.shared` service that the host app writes to.
    /// Record why the tunnel refused to start, where the host app can read it.
    ///
    /// The extension is a separate process with no UI. Its `os_log` output is
    /// invisible to a TestFlight user, and `completionHandler(error)` reaches
    /// NetworkExtension rather than the app — iOS does not reliably forward the
    /// reason to `lastDisconnectError`. So a provider that fails at startup
    /// presents in the app as a tunnel that simply never comes up, with nothing
    /// to act on.
    ///
    /// The shared keychain is reused as the channel deliberately: it is already
    /// entitled on both sides and already works, whereas an App Group would mean
    /// a new entitlement and regenerating both provisioning profiles.
    ///
    /// Stable, payload-free discriminant for an error: the enum case name (or
    /// type name) WITHOUT associated values — so `.dnsResolution(endpoint)`
    /// logs as "dnsResolution", never the endpoint, and a parse error never
    /// logs the config line (which can be the private key).
    private static func errorDiscriminant(_ error: Error) -> String {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum, let caseName = mirror.children.first?.label {
            return "\(type(of: error)).\(caseName)"
        }
        return String(describing: type(of: error))
    }

    /// Payload-free summary of a tunnel log line, for the PUBLIC half of the
    /// split log in `wgLogger`.
    ///
    /// Take the text before the first ": " -- Go wraps causes as
    /// `"<context>: <cause>"`, and the cause is what carries addresses
    /// (`*net.OpError` renders as `"write udp <laddr>-><raddr>: ..."`) -- then
    /// scrub what remains.
    ///
    /// The scrub is NOT belt-and-braces. The first draft published the head
    /// unconditionally on the theory that an address always follows the
    /// separator; that is false for a site in this very repo.
    /// `WireGuardAdapter.swift:409` logs, at error level,
    ///   "Failed to resolve endpoint \(resolutionError.address): ..."
    /// and `DNSResolutionError.address` is the bare hostname with no port
    /// (`DNSResolver.swift:58`), so the endpoint sits BEFORE the first ": ".
    /// That line fires on `startTunnel` and on every network change, i.e.
    /// exactly when a user is roaming.
    ///
    /// A second draft caught it only because production node names contain a
    /// digit (`de1.birdo.app`): the test required `isNumber` before treating a
    /// token as an address, so `frankfurt.birdo.app` would have published
    /// cleanly. A naming convention enforced nowhere is not a privacy control.
    ///
    /// So: redact per TOKEN and on STRUCTURE alone. Any whitespace-separated
    /// token containing "." or ":" is replaced, which covers hostnames, IPv4,
    /// IPv6 and host:port with no digit test. wireguard-go's abbreviated peer
    /// id is `peer(____<U+2026>____)` over the base64 alphabet, which contains
    /// neither character, so the useful context survives -- as does the macOS
    /// bring-up failure that motivated public error logging ("Unable to update
    /// bind"). Android redacts hostnames structurally too (`BirdoApp.kt`);
    /// this brings the twins back into line.
    static func logSummary(_ message: String) -> String {
        let head = message.components(separatedBy: ": ").first ?? message
        let scrubbed = head
            .split(separator: " ", omittingEmptySubsequences: false)
            .map { token -> String in
                token.contains(".") || token.contains(":") ? "<redacted>" : String(token)
            }
            .joined(separator: " ")
        return String(scrubbed.prefix(120))
    }

    /// Diagnostic strings only — never key material, never the endpoint.
    /// Callers must pass pre-sanitised discriminants (see `errorDiscriminant`);
    /// the os_log below stays %{private}@ as defence in depth so a future call
    /// site that slips an interpolated error in cannot reach sysdiagnose.
    private func recordFailure(_ reason: String) {
        os_log("Tunnel start failed: %{private}@", log: log, type: .error, reason)
        guard let data = reason.data(using: .utf8) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.birdo.vpn.shared",
            kSecAttrAccount as String: "last_tunnel_error",
            kSecAttrAccessGroup as String: Self.sharedAccessGroup,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    /// The heartbeat bearer token: read from the shared keychain when the host
    /// named it (`hb-access-token-ref`, 1.4.32+), else the token a pre-1.4.32
    /// host put in the profile directly. nil when neither is usable.
    private func resolveHeartbeatToken(ref: String?, legacy: String?) -> String? {
        let name = (ref ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = name.isEmpty ? legacy : readSharedKeychain(account: name)
        guard let token = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        return token
    }

    private func readSharedKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.birdo.vpn.shared",
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: Self.sharedAccessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// What a heartbeat is sent with, for one key.
struct HeartbeatCredentials {
    let keyId: String
    let token: String
    let clientVersion: String
}

/// The key and the token never print.
extension HeartbeatCredentials: CredentialRedacting {
    var redactedFields: [(label: String, value: String)] {
        [("keyId", Redaction.marker), ("token", Redaction.marker), ("clientVersion", clientVersion)]
    }
}

// MARK: - Errors

enum TunnelError: Error, LocalizedError {
    case missingConfig
    case invalidConfig
    case adapterFailed(String)
    /// The backend heartbeat reported the peer is no longer valid (revoked or
    /// free-tier evicted). Tearing down on this is what stops a dead peer from
    /// blackholing all traffic under the kill switch.
    case connectionRevoked
    /// The re-dial circuit breaker ran out of budget for this node
    /// (P1-ios-redial-loop-blackhole). Used where stopping actually restores
    /// traffic: a dead tunnel with no on-demand rule armed, and a start that
    /// tripped the breaker (MR-2829), which has no tunnel to hold.
    case circuitBreakerTripped

    var errorDescription: String? {
        switch self {
        case .missingConfig: return "Missing tunnel configuration"
        case .invalidConfig: return "Invalid tunnel configuration"
        case .adapterFailed(let msg): return "Tunnel adapter failed: \(msg)"
        case .connectionRevoked: return "Connection has been revoked. Please reconnect."
        case .circuitBreakerTripped:
            return "Birdo stopped reconnecting to this server after repeated failures."
        }
    }
}

// MARK: - Certificate Pinning (extension copy)

/// SPKI pinning for the session of the heartbeat and the dead-key probe
/// (`DeadKeyProbePinningDelegate`) and for the heartbeat's way through the
/// tunnel (TunnelHeartbeatTransport): one pin set, one check.
///
/// The appex and the host app do not share source files, so — exactly like
/// `sharedAccessGroup` above — this is a deliberate per-target copy of the
/// host's `APIClient.PinningDelegate`, and the PIN SET below MUST stay in
/// lockstep with it (and with Android's `NetworkModule.kt` /
/// `network_security_config.xml`). Pin-set expiration: 2028-06-01.
///
/// Fails CLOSED on every uncertain path: standard CA validation for the host
/// first, then at least one certificate in the chain must match a pinned SPKI
/// hash; an unreadable chain or key refuses rather than falling through
/// (`PinnedTrust`, HeartbeatTrust.swift).
enum HeartbeatPins {
    /// Base64-encoded SHA-256 hashes of the SubjectPublicKeyInfo (SPKI) of
    /// every certificate we accept, anywhere in the chain.
    ///
    /// SOURCE OF TRUTH: `third_party/cert-pins.json` (vendored from
    /// `birdo-shared/cert-pins.json`); `scripts/check-cert-pins.sh` enforces
    /// that this set matches it, and matches the three other copies, in CI.
    ///
    /// This delegate fails CLOSED, which makes a stale pin set here worse than
    /// anywhere else in the app: the heartbeat simply stops. Live chain
    /// measured 2026-08-22: leaf CN=birdo.app -> WE1 -> GTS Root R4.
    private static let pins: Set<String> = [
        // --- live in the presented chain ---
        // WE1 — Google Trust Services intermediate
        "kIdp6NNEd8wsugYyyIYFsi1ylMCED3hZbSR8ZFsa/A4=",
        // GTS Root R4 — the actual trust anchor api.birdo.app chains to.
        // ADDED 2026-08-22. Until now WE1 was the ONLY pin here that could ever
        // match, and this delegate cancels the challenge when nothing matches,
        // so a leaf moving off WE1 would have killed the tunnel heartbeat
        // outright with no remote recovery.
        "mEflZT5enoR1FuXLgYYGqnVEoZvmf9c2bVBpiOjYQ0c=",
        // GTS Root R1 (root of the second chain Cloudflare serves, to clients that accept only RSA)
        "hxqRlPTu1bMS/0DITB1SSu0vd4u/8l8TjPgfaAp63Gc=",
        // WR1 (Google Trust Services RSA intermediate, in that same second chain)
        "yDu9og255NN5GEf+Bwa9rTrqFQ0EydZ0r1FCh9TdAW4=",

        // --- dormant: cross-CA insurance, not in today's chain ---
        // GlobalSign ECC Root CA - R4 (alternate Google cross-sign anchor)
        "CLOmM1/OXvSPjw5UOYbAf9GKOxImEp9hhku9W90fHMk=",
        // ISRG Root X1 — Let's Encrypt root. The check runs on the verified
        // chain, so this pin covers every chain that ends at this root, whether
        // or not the server sends it. It does not cover YE1 to YE3 below: their
        // chain can end at ISRG Root X2, which is not pinned.
        "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=",
        // Let's Encrypt R10 (RSA issuing intermediate)
        "K7rZOrXHknnsEhUH8nLL4MZkejquUuIvOIr6tCa0rbo=",
        // Let's Encrypt R11 (RSA issuing intermediate)
        "bdrBhpj38ffhxpubzkINl0rG+UyossdhcBYj+Zx2fcc=",
        // Let's Encrypt E5 (ECDSA issuing intermediate)
        "NYbU7PBwV4y9J67c4guWTki8FJ+uudrXL0a4V4aRcrg=",
        // Let's Encrypt E6 (ECDSA issuing intermediate)
        "0Bbh/jEZSKymTy3kTOhsmlHKBB32EDu1KojrP3YfV9c=",
        // Let's Encrypt YE1 (ECDSA issuing intermediate)
        "brzvtCELCIZUo4sD/qPX0ccRtPsd3DY6RfmxpOU9oB4=",
        // Let's Encrypt YE2 (ECDSA issuing intermediate; it issued Cloudflare's last backup certificate)
        "s/tdAOmUzd8syaTuqfgGvFcn6DzA5Cmb+Vby1ST+U3Y=",
        // Let's Encrypt YE3 (ECDSA issuing intermediate, held in reserve)
        "ppiiCCS+BOR6GjPE+kiHMb6SAR8jox6QDiyibJwqz84=",
        // ISRG Root YE (root of YE1, YE2 and YE3)
        "sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=",
    ]

    /// True only when `trust` passes standard validation as `host` AND at least
    /// one certificate in its chain matches a pinned SPKI. The decision itself
    /// is `PinnedTrust.isTrusted` (HeartbeatTrust.swift), which the unit tests
    /// run against certificate fixtures; this supplies the pin set.
    static func isTrusted(_ trust: SecTrust, host: String) -> Bool {
        PinnedTrust.isTrusted(trust, host: host, pins: pins)
    }
}

/// The delegate of `deadKeyProbeSession`, which carries the heartbeat and the
/// dead-key probe (owner decision MR-2339 option (a)) outside the tunnel. Both
/// are pinned with the one pin set and the one decision
/// (`HeartbeatPins.isTrusted`, `PinnedTrust`). Fails CLOSED: a server-trust
/// challenge that does not pass is cancelled.
private final class DeadKeyProbePinningDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if HeartbeatPins.isTrusted(trust, host: challenge.protectionSpace.host) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
