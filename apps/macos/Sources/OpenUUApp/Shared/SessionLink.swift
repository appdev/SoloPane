import SwiftUI

enum StreamNetworkTier: String, Sendable {
    case lan
    case wanDirect = "wan_direct"
    case wanRelay = "wan_relay"
}

struct HostAppIconPolicy {
    private var compactSession: UInt64?

    func useCompactIcons(on tier: StreamNetworkTier?) -> Bool {
        tier == nil || tier == .wanRelay
    }

    mutating func sent(session: UInt64, compact: Bool) {
        compactSession = compact ? session : nil
    }

    mutating func takeUpgrade(session: UInt64, tier: StreamNetworkTier?) -> Bool {
        guard compactSession == session, !useCompactIcons(on: tier) else { return false }
        compactSession = nil
        return true
    }
}

/// Keep the selected path with its quality tier, independently for each session.
struct SessionLink: Sendable {
    let tier: StreamNetworkTier
    let transport: String?
    var rtt: UInt32 = 0

    var isTailscale: Bool { transport == "tailscale" || transport == "tailscale_pending" }
    var isPending: Bool { transport == "tailscale_pending" }

    var color: Color {
        if isPending { return .secondary }
        return tier == .wanRelay ? .orange : .green
    }

    var label: String {
        if isPending { return L10n.t("tier.ts_pending") }
        switch tier {
        case .lan:
            return L10n.t("tier.lan")
        case .wanDirect:
            switch transport {
            case "tailscale": return L10n.f("tier.direct_fmt", "Tailscale")
            case "iroh": return L10n.f("tier.direct_fmt", "Iroh")
            case "webrtc": return L10n.f("tier.direct_fmt", "WebRTC")
            default: return L10n.t("tier.wan_direct")
            }
        case .wanRelay:
            switch transport {
            case "tailscale": return L10n.f("tier.relay_fmt", "Tailscale")
            case "iroh": return L10n.f("tier.relay_fmt", L10n.t("brand.name"))
            default: return L10n.t("tier.wan_relay")
            }
        }
    }

    var badge: String { rtt > 0 ? "\(label) · \(rtt)ms" : label }
}
