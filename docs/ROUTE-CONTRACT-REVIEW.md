# Route contract review: Android and iOS (MR-953)

Recorded 2026-10-15 against Mobile-Client `main` 4a760dd2 plus the PR that adds
this file. Line numbers are at that tree, and were re-checked unchanged after
`main` moved to a3a33991 (#489 changed build files, notices and one test, none
of the files cited here).

## The question

Desktop #200 (OPEN-WORK F8) fixed a silent failure: a route the OS refused was
logged and dropped, the tunnel still came up, and the app said Connected while
traffic left outside it. The mobile apps do not add routes the way the desktop
does. Their contract is different:

- **Android:** `VpnService.protect()` on the tunnel's own UDP sockets, and
  `VpnService.Builder.addRoute` for the captured prefixes.
- **iOS / macOS:** the AllowedIPs written into the tunnel profile, which
  WireGuardKit turns into `includedRoutes` and applies with
  `setTunnelNetworkSettings`.

The question for each step: when it fails, does the connect fail (or fail
closed), or does the app still report a working tunnel?

## Android

| Step | Where | On failure | Test |
| --- | --- | --- | --- |
| Protect wg-go's UDP sockets from the tunnel (D-6: the app is inside its own tunnel) | `BirdoVpnService.protectTunnelSockets` (`BirdoVpnService.kt:2480-2507`); the verdict is `TunnelSocketProtection.complete` (`TunnelRouting.kt:143-165`) | At least one socket must exist and every socket that exists must be protected. Otherwise `socket_protect_failed` is reported and the connect fails, block first (`:2099-2102`); a live rebuild fails closed (`:2817-2820`). | `TunnelRoutingTest` (`TunnelSocketProtection.complete`: both, one, none, either unprotected); `BirdoVpnServiceLifecycleTest:672` "a socket that cannot be protected fails the connect, block first" |
| Capture IPv4 | `buildVpnInterface` (`:2214`): each server prefix is added in the loop at `:2366-2376`; then the IPv4 default floor at `:2417-2432` | A prefix the Builder rejects (for example host bits, `10.0.0.1/8`) is logged and skipped. If no IPv4 default results, one is added; if that fails, `connect_v4_default_route_failed` is reported and the interface is not built (fails closed: kill switch plus an error). | Lifecycle and `WireGuardConfigBuilder` tests |
| Capture IPv6 | `:2378-2395`: `::/0` is added whenever the server omitted it; a node without IPv6 leaves the tunnel without an IPv6 address, so IPv6 is dropped inside it | A failed `::/0` is reported (`connect_v6_blackhole_route_failed`) and the connect proceeds. This is deliberate and is the one leak-shaped path: it is visible in every fault channel rather than silent. | (reported path) |
| Build the interface | `establish()` (`:2458`) | `null` (consent revoked, another VPN, a route the Builder rejected) is reported as `connect_establish_refused` and fails the connect (`:2036-2047`). | Lifecycle tests |
| API calls around the tunnel | The bypass client's sockets are protected before they connect (`ProtectingSocketFactory`, `ApiRouting.kt`) | A refused protect reports false to OkHttp, never a silent unprotected socket. | `ApiRoutingTest` |

**Verdict:** no silent failure of this class on Android. Every failure either
fails the connect or fails closed, except the IPv6 blackhole route, which is
reported. Nothing changed here.

## iOS and macOS

| Step | Where | On failure | Test |
| --- | --- | --- | --- |
| Validate the server's list | `VPNConnectionConfig.validate` (`ConnectWire.swift:243-251`) | An unparseable CIDR or more than 32 entries refuses the connect before any profile is written. | `TunnelRoutesTests.testValidationRefusesAnInvalidAllowedIP` |
| Build AllowedIPs | `TunnelRoutes.allowedIPs` (new in this PR), called from `VPNManager.buildRedactedWireGuardConfig` (`VPNManager.swift:1005`) | No entries become the full tunnel; `::/0` and `0.0.0.0/0` are always present, as on Android; every entry is written as its network address. | `TunnelRoutesTests` |
| AllowedIPs to `includedRoutes` | WireGuardKit `PacketTunnelSettingsGenerator.includedRoutes` (`PacketTunnelSettingsGenerator.swift:148-170`, vendored) | The interface addresses are masked (`maskedAddress()`, `:154`, `:158`), but each peer AllowedIP becomes a route exactly as written (`:164-170`). Until this PR, `10.0.0.1/8` reached `NEIPv4Route` with its host bits. Now `TunnelRoutes` clears them first. WireGuard masks AllowedIPs itself, so the tunnel carries the same prefix. | `TunnelRoutesTests.testHostBitsAreCleared`, `testEveryRouteIsANetworkAddress` |
| Apply the settings | `WireGuardAdapter.setNetworkSettings` (vendored, local patch 5), on start, update and resume | An error from `setTunnelNetworkSettings` throws `.setNetworkSettings`. `adapter.start` then completes with that error and `PacketTunnelProvider` fails `startTunnel` with `TunnelError.adapterFailed`, so the system reports the start failed, not Connected. No answer at all is asked once more, then fails the same way (MR-953 F4, `TunnelSettingsApply`); a start that fails so is charged to the circuit breaker like a dead tunnel (MR-2829, `TunnelStartCharge`). A resume after a path change that cannot apply them is retried, then treated as a dead tunnel (`TunnelResumeWatchdog`). | `TunnelSettingsApplyTests`, `TunnelResumeWatchdogTests`, `TunnelStartChargeTests`, `TunnelSettingsApplyWiringTests`; guard: `MobileMiscRowsGuardTest` pins the provider's error completion |
| "Protected" | MR-974: only after a handshake is proven on the session (`TunnelProof`) | — | `TunnelProofTests` |
| Kill switch | `includeAllNetworks` (`KillSwitchProfile.swift`) | With the kill switch on, the system routes everything into the tunnel whatever `includedRoutes` says, and drops what cannot go through it. | `KillSwitchProfileTests` |
| Route precedence | `enforceRoutes`, always on (`KillSwitchProfile.swift`, MR-953 F2) | The tunnel's routes take precedence over a more specific local or DHCP-pushed route. It routes; it blocks nothing while the tunnel is down. | `KillSwitchProfileTests` (every combination of kill switch and Local Network Sharing) |
| IPv6 on a v4-only node | WireGuardKit `PacketTunnelSettingsGenerator.generateNetworkSettings` (vendored, local patch 6, MR-953 F3) | With no IPv6 address from the node, the tunnel gets a placeholder address (`TunnelIPv6Blackhole`), so `::/0` goes into an addressed interface and IPv6 is dropped inside the tunnel. | `TunnelIPv6BlackholeTests`, `PacketTunnelSettingsGeneratorTests`; guard: `TunnelRouteContractGuardTests` |

### The settings timeout (MR-953 F4), fixed

`WireGuardAdapter.setNetworkSettings` used to wait 5 s for the system's
callback and, when none arrived, log "setTunnelNetworkSettings timed out after
5 seconds; proceeding anyway" and carry on as if the routes were applied. With
the kill switch OFF, traffic could then leave outside the tunnel while the app
showed Protected; the MR-974 handshake proof does not catch it, because the
handshake travels to the endpoint over the physical interface either way.

Now (vendored WireGuardKit, local patch 5) it asks once more and then fails the
start or the update. A resume after a path change stays paused (traffic held)
while a timer retries it (`TunnelResumeWatchdog`, 5 s and 10 s later); if it
still cannot resume, the provider treats the tunnel as dead and sends it
through the circuit breaker, instead of leaving the system saying connected
with no connectivity. Upstream signalled its condition without the lock, which
could turn an early answer into a timeout; that is fixed with it. A success
from any request is final, an error only from the latest one. One dead tunnel
is charged to the breaker once per session (`TunnelChargeLatch`), whichever
detector reports it first, so a held tunnel whose resume later fails does not
spend a second re-dial. A start whose settings were never applied is charged
the same way (MR-2829): before, on-demand re-dialled it every 10 s or so and
the breaker never counted it. There is no tunnel to hold at a start, so a start
that trips the breaker fails with the breaker's error, and the app's fail-open
turns on-demand off the next time the app runs. Nothing gates a start on the
trip, so while the app stays suspended on-demand keeps re-dialling, each attempt
still waiting out the settings. A re-dial that comes up and proves a handshake
spends the trip: the extension clears it, so the app does not stop that working
tunnel (`TunnelCircuitBreaker.handshakeSpendsTrip`). A trip whose cooldown has
lapsed is spent too, and the next failure starts a fresh streak.

### Route precedence (MR-953 F2) and IPv6 on a v4-only node (MR-953 F3), fixed

`enforceRoutes` used to follow the kill switch. With the kill switch off, a
route pushed by the local network (DHCP option 121) could win over the tunnel's
default route, and Local Network Sharing OFF was not delivered: the system
honours `excludeLocalNetworks` only next to `enforceRoutes` or
`includeAllNetworks`. Now `enforceRoutes` is always on, and Local Network
Sharing decides `excludeLocalNetworks` alone (`KillSwitchProfileFlags`).

On a node that assigns no IPv6 address, the tunnel had no IPv6 address either
while `::/0` was routed into it, and nothing showed that the system installs a
route into such an interface. The placeholder address makes it explicit. A node
that assigns IPv6 keeps exactly what it assigned.

Both device checks are still owed: a network that pushes an option 121 route,
and native IPv6 on a dual-stack network with a v4-only node, each with the kill
switch off.

### Excluded routes

iOS sets no `excludedRoutes`: there is no split tunnelling on iOS. The local
network follows `excludeLocalNetworks` (the user's Local Network Sharing
setting, `VPNManager.connect`), and the kill-switch exemptions are decided in
`KillSwitchProfile` (MR-1728).

**Verdict:** one silent shape was found and fixed: a host-bits AllowedIP went
into `includedRoutes` unmasked. The residual path once recorded here (the
settings timeout) is fixed above (MR-953 F4). The floors
that already existed (full tunnel, IPv6 blackhole, no split tunnel) now have
tests; before this PR they were inside `VPNManager`, which the unit-test bundle
cannot compile.

### Extension heartbeat (MR-953 F1, MR-2339)

The extension's 30 s heartbeat used a URLSession, which NetworkExtension routes
outside the provider's own tunnel: the bearer token, the key id and a lookup of
api.birdo.app left from the user's real IP every 30 s.

**In use: still that way, as in 1.4.40.** The beat goes out on
`deadKeyProbeSession`, pinned (`HeartbeatPins`, `PinnedTrust`). The way through
the tunnel is in the tree with its tests, and nothing uses it: it has not run on
a device yet, and a beat that never arrives costs a working tunnel its key after
12 minutes. When it has run, one line goes back
(`PacketTunnelProvider.sendHeartbeat`), and
`TunnelRouteContractGuardTests.testTheHeartbeatGoesOutAsIn1440` with it. Until
then an answered beat proves the key and never the tunnel, so it does not take
back a tunnel the breaker holds (`HeldTunnel`): only data that arrived does.

The way THROUGH the tunnel, not in use yet (`TunnelHeartbeatTransport`):
Network.framework on `virtualInterface`
(iOS 18 / macOS 15), `createTCPConnectionThroughTunnel` before that, TLS 1.2 or
newer, SPKI-pinned (`HeartbeatPins`, `PinnedTrust`). With no way into the
tunnel the beat is skipped; it is never sent around the tunnel. Tests:
`HeartbeatHTTPTests`, `HeartbeatExchangeTests`, `HeartbeatTrustTests`,
`TunnelRouteContractGuardTests`.

One request stays outside whichever way the beat goes, by the owner's decision
of 2026-12-05 (option (a)): the MR-1623 dead-key probe (`deadKeyProbeSession`,
pinned with the same pins and decision). It is sent only right after the tunnel
was judged dead, when only an answer from outside the tunnel can arrive; that
is how a revoked or reaped key is found on a dead tunnel. The probe's send is
its one switch point, and `TunnelRouteContractGuardTests` fails if a URLSession
request other than the beat's and the probe's appears in the provider.

The cost of a beat that goes through the tunnel: its `{valid:false}` answer
arrives only while the node still carries the peer. A node that has already
dropped the peer carries nothing; the dead-tunnel check (MR-1622) and the
dead-key probe find that instead.

#### Bounds and accepted costs (MR-2833, from #710's review)

The first point is about the probe and holds now. The others are about the way
through the tunnel.

- **How often the probe leaves the tunnel.** Only after a dead-tunnel verdict.
  When the answer hands the session to the host and the verdict was the fast
  20 s rule, the provider keeps watching (`DeadTunnelProbe.decision`,
  `.keepWatching`). That resets the rule's clock, so the next verdict, and the
  next probe, comes about 30 s later: one 10 s tick for the clock to start,
  then 20 s of unanswered sends. Once the last handshake is 180 s old, the
  stall backstop fires on the first tick after a reset, and its verdict
  re-dials or charges the breaker without another wait. So one dead episode
  sends at most about 7 probes outside the tunnel, each bounded by
  `DeadTunnelProbe.timeout` (5 s). A healthy tunnel sends none.
- **No virtual interface, no beat.** On iOS 18 / macOS 15,
  `virtualInterface` is nil until the tunnel's settings are applied and after
  it stops. The beat is then skipped ("Heartbeat skipped: no route into the
  tunnel") and the next one tries again 30 s later. It does not fall back to
  `createTCPConnectionThroughTunnel`: that is deprecated there, and with no
  interface up there is no tunnel to go through.
- **A full TLS handshake every beat.** Each beat is a new connection with
  `Connection: close`, and the iOS 18 path turns session resumption off, so
  every beat is a full handshake, two a minute. Accepted. Resumption would
  skip the verify block, and with it the pin check, on a resumed connection. A
  connection kept open between beats would need its own liveness handling
  inside the extension's memory ceiling.
- **The iOS 17 / macOS 14 path's TLS settings.** Its TLS is configured through
  `NWTLSParameters`, deprecated since iOS 18 / macOS 15. It sets the TLS 1.2
  floor, but it does not narrow the cipher suites to ATS's or turn resumption
  off explicitly, as the iOS 18 path does. Accepted for now:
  - the pin check runs in `evaluateTrust` on the chain the connection
    presents;
  - nothing is written until that check approved THIS connection
    (`PinnedWriteGate`), so a connection that skipped it fails closed;
  - the path runs only on the deployment floors;
  - a change to it cannot be tested on CI. The unit bundle cannot link
    NetworkExtension, so only a device session on iOS 17 would show it.

  Narrowing the suites through `SSLCipherSuites` is a decision for the lead.

Device checks (the owner's, and they gate the merge): during a healthy session
a capture on the physical interface shows no TLS to api.birdo.app from the
extension (the probe fires only after a dead-tunnel verdict), and the server's
lastSeen keeps moving with the app in the background.
