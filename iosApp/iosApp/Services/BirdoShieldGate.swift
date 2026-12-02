import Foundation

/// BirdoShield (D18) FLEET GATE — the PURE half of "may the toggle claim to work".
///
/// This file deliberately imports nothing beyond Foundation: the BirdoVPNTests
/// unit bundle compiles it directly (un-hosted, no app host, no SwiftUI), so
/// the rule is pinned by tests rather than by a device run nobody repeats.
/// `VpnSettingsView.swift` and `SettingsViewModel.swift` cannot be compiled
/// into that bundle — they pull in the whole app — which is why the decision
/// does not live there. Same shape as QuickSelect.swift and LiveRebuild.swift.
///
/// WHAT IT GUARDS. `DNS_FILTERING_ENABLED` is a fleet-wide rollout switch.
/// While it is off, birdo-web's `WireguardService.resolveDnsServers` IGNORES
/// the per-device `dnsFiltering` connect flag and hands the tunnel the normal
/// resolver — so a BirdoShield row the user can switch ON is a claim about
/// what the server will do that the server will not honour. birdo-web#465
/// publishes the switch as `dnsFilteringAvailable` on `GET /api/client-config`
/// so every client can ask. Android's twin is `birdoShieldRowState` in
/// `VpnSettingsScreen.kt`; the desktop twin is `fleetGateOff` in
/// `src/screens/VpnSettings.tsx`.

/// `GET /api/client-config` — only the fields this client acts on.
///
/// Not a full mirror of the payload: it also serves cert pins (vendored into
/// `third_party/` and enforced from there), the rest of the per-plan feature
/// entitlements and consent copy. Of `features`, only `customDns` (owner item
/// 40) and the three flags a plan gates (MR-1517, `planGates`) are read: the
/// subscription names the plan but not what it includes, so this map is the
/// server's only word on it. Of `plans`, only `RECON.bandwidthLimitGb`
/// (MR-1980). Unknown keys are ignored, so web-side additions never break a
/// shipped client.
struct ClientConfigResponse: Decodable, Sendable {
    /// Is DNS filtering switched on for the fleet this account dials?
    ///
    /// `nil` (key absent — a web deploy older than #465) means UNKNOWN, which
    /// is NOT `false`. See `BirdoShieldGate.row(preference:available:)`.
    let dnsFilteringAvailable: Bool?
    /// Owner item 40: `features.<PLAN>.customDns`, keyed by UPPERCASED plan
    /// id. birdo-web serves `features` as one object per plan (RECON /
    /// OPERATIVE / SOVEREIGN). Empty when absent. See `CustomDnsGate`.
    let customDnsByPlan: [String: Bool]
    /// A flat `features.customDns`, should the payload ever carry one. It
    /// applies to every plan and wins over the per-plan map.
    let customDnsForAllPlans: Bool?
    /// MR-1517: the server's plan-gating table, `features.<PLAN>.<feature>`
    /// for each `PlanFeature`, keyed by UPPERCASED plan id. Only the flags it
    /// gave as JSON booleans; empty when absent. Read through `PlanGate`.
    let planGates: [String: [PlanFeature: Bool]]
    /// MR-1980 (birdo-web#708): the free plan's monthly cap, from
    /// `plans.RECON.bandwidthLimitGb`. `nil` when the server publishes none
    /// (older than #708), or the value is not `FreePlanCap.usable` (a whole
    /// number of GB, 1...100,000) — `null` there means unlimited, which says
    /// nothing about a free cap. Each
    /// `plans` entry also carries the web checkout's prices; those are never
    /// read, because the App Store sells at its own. See `FreePlanCap`.
    let freePlanCapGb: Double?

    private enum CodingKeys: String, CodingKey {
        case dnsFilteringAvailable, features, plans
    }

    private struct FeatureKey: CodingKey {
        let stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    private struct PlanFeatures: Decodable {
        let customDns: Bool?
    }

    private struct PlanLimits: Decodable {
        let bandwidthLimitGb: Double?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dnsFilteringAvailable = try c.decodeIfPresent(Bool.self, forKey: .dnsFilteringAvailable)
        // `features` is read field by field under `try?`: a shape this build
        // does not expect must cost only the custom-DNS flag (which then
        // defaults to available), never the BirdoShield gate above.
        var byPlan: [String: Bool] = [:]
        var flat: Bool?
        var gates: [String: [PlanFeature: Bool]] = [:]
        if let features = try? c.nestedContainer(keyedBy: FeatureKey.self, forKey: .features) {
            for key in features.allKeys {
                if key.stringValue == "customDns" {
                    flat = try? features.decode(Bool.self, forKey: key)
                    continue
                }
                if let plan = try? features.decode(PlanFeatures.self, forKey: key),
                   let value = plan.customDns {
                    byPlan[key.stringValue.uppercased()] = value
                }
                // MR-1517: flag by flag, so one of an unexpected type costs
                // only that flag (it then falls back to `PlanFeature.minPlan`).
                if let flags = try? features.nestedContainer(keyedBy: FeatureKey.self, forKey: key) {
                    var given: [PlanFeature: Bool] = [:]
                    for feature in PlanFeature.allCases {
                        guard let flagKey = FeatureKey(stringValue: feature.rawValue),
                              let value = try? flags.decodeIfPresent(Bool.self, forKey: flagKey) else { continue }
                        given[feature] = value
                    }
                    if !given.isEmpty { gates[key.stringValue.uppercased()] = given }
                }
            }
        }
        customDnsByPlan = byPlan
        customDnsForAllPlans = flat
        planGates = gates
        // `plans` the same way: a shape this build does not expect costs only
        // the free cap (the paywall then falls back), never the gates above.
        var freeCap: Double?
        if let plans = try? c.nestedContainer(keyedBy: FeatureKey.self, forKey: .plans) {
            for key in plans.allKeys where key.stringValue.uppercased() == "RECON" {
                if let recon = try? plans.decode(PlanLimits.self, forKey: key),
                   let gb = FreePlanCap.usable(recon.bandwidthLimitGb) {
                    freeCap = gb
                }
            }
        }
        freePlanCapGb = freeCap
    }
}

/// Custom DNS servers — may this account's plan use the setting?
///
/// Owner item 40 (2026-10-01): Custom DNS is available on EVERY plan. It used
/// to be locked to SOVEREIGN in the app itself (the row rendered as an upsell
/// for everyone else); that client-side gate is gone. What remains is the
/// server's say: if `/api/client-config` carries a `customDns` flag for the
/// plan, it is honoured — the backend now sends `true` for every plan — and
/// when it says nothing (no config yet, an unreachable web app, an older
/// deploy, a guest before consent) the setting is AVAILABLE.
enum CustomDnsGate {
    /// - Parameters:
    ///   - plan: the plan id ("RECON" | "OPERATIVE" | "SOVEREIGN"), any case.
    ///   - config: the last decoded client config, or nil if none yet.
    static func isAvailable(plan: String, config: ClientConfigResponse?) -> Bool {
        guard let config else { return true }
        if let all = config.customDnsForAllPlans { return all }
        return config.customDnsByPlan[plan.uppercased()] ?? true
    }
}

/// MR-1517: the features a plan gates, by the names `/api/client-config` gives
/// them under `features.<PLAN>`, and the lowest plan that has each one.
///
/// `minPlan` is the table the owner decided on 2026-10-07 (Stealth from
/// OPERATIVE; Multi-Hop and Port Forwarding on SOVEREIGN), the same rules the
/// backend's `planAllows` enforces. The SERVER's table wins wherever it gave a
/// flag; this is what a plan or feature it said nothing about falls back to
/// (no config yet, an older deploy, no network). Android's twin is
/// `PlanFeature` in the shared module, Desktop's `FEATURE_MIN_PLAN`.
/// iOS has no Stealth (no Xray transport); the flag is decoded for parity.
enum PlanFeature: String, CaseIterable, Sendable {
    case stealthMode, multiHop, portForwarding

    var minPlan: String {
        switch self {
        case .stealthMode: return "OPERATIVE"
        case .multiHop, .portForwarding: return "SOVEREIGN"
        }
    }
}

/// MR-1517: the ONE plan gate for Multi-Hop and Port Forwarding on iOS. Every
/// lock and upsell asks this, so a change to the server's table reaches all of
/// them. Kept in this Foundation-only file so the BirdoVPNTests bundle compiles
/// it (PlanGateTests); the views that call it cannot be compiled there.
enum PlanGate {
    /// The plans, lowest first.
    static let planIds = ["RECON", "OPERATIVE", "SOVEREIGN"]

    private static func rank(_ plan: String) -> Int {
        switch plan {
        case "SOVEREIGN": return 2
        case "OPERATIVE": return 1
        default: return 0
        }
    }

    /// Whether `plan` has `feature`: the server's flag for that plan when it
    /// gave one, else `PlanFeature.minPlan`. `nil` while the plan is not known
    /// (the subscription has not loaded), so a caller decides what that means
    /// rather than guessing. A plan slug this build does not know reads only
    /// its own server flag, never another plan's, and otherwise ranks as the
    /// free tier.
    static func has(plan: String?, config: ClientConfigResponse?, feature: PlanFeature) -> Bool? {
        guard let plan else { return nil }
        let id = plan.trimmingCharacters(in: .whitespaces).uppercased()
        if let said = config?.planGates[id]?[feature] { return said }
        return rank(id) >= rank(feature.minPlan)
    }

    /// The lowest plan that has `feature`, for the upsell's plan badge; the
    /// built-in `minPlan` if none does.
    static func lowestPlan(with feature: PlanFeature, config: ClientConfigResponse?) -> String {
        planIds.first(where: { has(plan: $0, config: config, feature: feature) == true }) ?? feature.minPlan
    }
}

enum BirdoShieldGate {
    /// Everything the BirdoShield row renders, derived in ONE place.
    ///
    /// The switch position, whether the row responds to a tap, and which
    /// subtitle it shows all have to agree about whether the feature can do
    /// anything. Deriving them separately at three call sites is how a row ends
    /// up reading ON while greyed out.
    ///
    /// Owner decision 2026-11-13: while the FLEET gate is off the row is HIDDEN
    /// (`isVisible == false`), not shown with a "not available" reason. It
    /// returns by itself if the gate is ever turned on. One exception (MR-2373,
    /// owner 2026-11-25): a gate turned off while a connected session dialled
    /// under it still filters keeps the row, with the note, until that session
    /// ends.
    struct Row: Equatable {
        let isOn: Bool
        let isEnabled: Bool
        /// False unless the fleet gate is known to be on: the row is not shown.
        let isVisible: Bool
        /// MR-2373: the CONNECTED session does not match what the gate now
        /// says, and the app does not re-dial for a gate flip (owner
        /// 2026-11-20), so the row says `nextConnectNotice`. Either the gate
        /// came ON after the session was dialled without it (the row reads the
        /// user's ON; the session does not filter yet), or it went OFF while the
        /// session, dialled under it, still filters (owner 2026-11-25: the row
        /// stays until that session ends; owner L1 2026-12-02: it reads OFF and
        /// is greyed, so the switch always shows what the NEXT connect gets).
        var appliesWhenNextConnected: Bool = false
    }

    /// The row's note while `Row.appliesWhenNextConnected` (owner 2026-11-20).
    /// Android's twin is `vpn_settings_birdoshield_next_connect`.
    static let nextConnectNotice = "Applies when you next connect"

    /// - Parameters:
    ///   - preference: the user's persisted per-device opt-in
    ///     (`UserDefaults` key `ConnectWire.dnsFilteringDefaultsKey`).
    ///   - available: the fleet gate — `true` on, `false` off, `nil` NOT KNOWN
    ///     YET (cold start before the fetch lands, an unreachable web app, or a
    ///     deploy older than birdo-web#465).
    ///
    /// Owner 2026-11-13: the row exists ONLY while the gate is known to be on
    /// (`available == true`). UNKNOWN (a cold start before the fetch lands, an
    /// offline device, an older web deploy) hides it, like an explicit off: a
    /// row that may be switched on for a feature the fleet does not offer is the
    /// lie this hides. It appears when the config fetch confirms the gate.
    ///
    /// Note what this does NOT do: it never writes. An unavailable gate makes
    /// the row read OFF, but `preference` is left untouched in UserDefaults, so
    /// the user's own choice comes back by itself when the gate does.
    ///
    /// - Parameter customDns: the user's Custom DNS switch (`UserDefaults` key
    ///   `custom_dns`). With it on, `TunnelDns.resolve` replaces the server's
    ///   resolver in the tunnel, so no session filters whatever the gate says,
    ///   and the note has nothing to promise in either direction (review of
    ///   #674, L3; Android's A1-024 term). The row's own Custom DNS override
    ///   (reading OFF with a reason, as Android does) is the separate iOS
    ///   A1-024 port.
    /// - Parameter sessionGate: MR-2373: the fleet gate the CONNECTED session
    ///   was dialled under (`VPNConnectionConfig.dialedShieldGate`), or `nil`
    ///   with no connected session. A gate the server turns on mid-session does
    ///   not re-dial (owner 2026-11-20), so a row that reads ON over a session
    ///   dialled with the gate off says `nextConnectNotice`. A gate turned OFF
    ///   mid-session (owner 2026-11-25) keeps the row while that session still
    ///   filters: it reads OFF, is greyed, and says the same note (owner L1,
    ///   2026-12-02: the switch shows what the next connect gets); after the
    ///   next connect it is hidden, as the 2026-11-13 rule says.
    static func row(preference: Bool, available: Bool?, customDns: Bool = false, sessionGate: Bool? = nil) -> Row {
        let unavailable = available != true
        let isOn = preference && !unavailable
        // MR-2373, owner 2026-11-25: the server turned the gate OFF, but the
        // connected session was dialled under it and still filters. The row
        // stays, with the note, until that session ends. Owner L1 (2026-12-02):
        // it reads OFF and greyed, the NEXT connect's state; the running
        // session is not reconfigured.
        let stillFiltering = available == false && sessionGate == true && preference && !customDns
        return Row(
            isOn: isOn,
            isEnabled: !unavailable,
            isVisible: !unavailable || stillFiltering,
            appliesWhenNextConnected: (isOn && !customDns && sessionGate == false) || stillFiltering
        )
    }

    /// MR-2373, review of #674 M1: the BirdoShield gate the live session was
    /// dialled under, kept across an app relaunch.
    ///
    /// The tunnel extension outlives the app (which is why `last_key_id` is
    /// persisted), so after iOS ends a backgrounded app the user can open it
    /// again under the SAME session. Held only in memory, the gate came back as
    /// unknown, and the row lost its note in both directions. The record is
    /// bound to that session's server key: it is read back only for the key the
    /// app restored, so another session, or another account's, never reads it,
    /// and the app forgets it when the session or its handle ends.
    ///
    /// Not a secret: the key id is the same handle `last_key_id` stores, and the
    /// gate is a boolean the server publishes to every client.
    enum SessionGateRecord {
        static let defaultsKey = "session_shield_gate"

        private struct Stored: Codable {
            let keyId: String
            let gate: Bool
        }

        /// Keep `gate` for the session `keyId` names. A gate without a key
        /// cannot be bound to a session, so `nil` in either forgets the record.
        static func save(gate: Bool?, keyId: String?, defaults: UserDefaults = .standard) {
            guard let gate, let keyId, !keyId.isEmpty,
                  let data = try? JSONEncoder().encode(Stored(keyId: keyId, gate: gate)) else {
                clear(defaults: defaults)
                return
            }
            defaults.set(data, forKey: defaultsKey)
        }

        /// The gate kept for the session `keyId` names, or `nil` (unknown) for
        /// any other key, no key, or a record that does not decode.
        static func restore(keyId: String?, defaults: UserDefaults = .standard) -> Bool? {
            guard let keyId, !keyId.isEmpty,
                  let data = defaults.data(forKey: defaultsKey),
                  let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  stored.keyId == keyId else { return nil }
            return stored.gate
        }

        static func clear(defaults: UserDefaults = .standard) {
            defaults.removeObject(forKey: defaultsKey)
        }
    }
}
