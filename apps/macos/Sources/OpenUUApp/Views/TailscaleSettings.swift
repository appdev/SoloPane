import AppKit
import SwiftUI

struct TailscaleSettings: View {
    @ObservedObject var state: AppState
    @ObservedObject var provider: TailscaleProvider
    @State private var confirmRemoval = false

    var body: some View {
        SettingsSectionCard(
            title: "Tailscale",
            trailing: {
                if provider.mode != .off {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(provider.state == "ready" ? Color.green : Color.orange)
                            .frame(width: 6.5, height: 6.5)
                        Text(L10n.t("ts." + provider.state))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        if !provider.ip.isEmpty {
                            Text(provider.ip)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        ) {
            VStack(spacing: 0) {
                SettingsRow(title: L10n.t("ts.source")) {
                    Picker(L10n.t("ts.source"), selection: Binding(
                        get: { provider.mode }, set: { provider.select($0) }
                    )) {
                        Text(L10n.t("ts.off")).tag(TailscaleProvider.Mode.off)
                        Text(L10n.t("ts.system")).tag(TailscaleProvider.Mode.system)
                        if provider.manifest != nil {
                            Text(L10n.t("ts.plugin")).tag(TailscaleProvider.Mode.plugin)
                                .disabled(!provider.installed)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                }

                if provider.mode == .off {
                    SettingsRowDivider()
                    Text(L10n.t(TailscaleProvider.systemCLI == nil ? "ts.intro" : "ts.found"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                } else {
                    SettingsRowDivider()
                    SettingsToggleRow(
                        title: L10n.t("ts.only"),
                        subtitle: L10n.t(provider.only ? "ts.strictHint" : "ts.autoHint"),
                        isOn: $provider.only
                    )

                    SettingsRowDivider()
                    HStack(spacing: 8) {
                        if provider.loginStep == .preparing {
                            Text(L10n.t(provider.openingLogin ? "ts.loginOpening" : "ts.loginPreparing"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        } else if provider.loginStep == .timedOut || provider.loginStep == .rejected {
                            Text(L10n.t(provider.loginStep == .timedOut ? "ts.loginTimeout" : "ts.loginRejected"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        if provider.mode == .system {
                            if provider.state != "ready" {
                                Button(L10n.t("ts.open")) {
                                    NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!)
                                }
                                .controlSize(.small)
                            }
                            Button(L10n.t("ts.refresh")) { provider.select(.system) }
                                .controlSize(.small)
                        } else if provider.loginStep == .ready || provider.loginStep == .preparing {
                            if provider.openingLogin { ProgressView().controlSize(.small) }
                            Button(L10n.t("ts.login")) {
                                provider.signIn { NSWorkspace.shared.open($0) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(provider.openingLogin)
                        } else if provider.state == "ready" {
                            Button(L10n.t("ts.logout")) { provider.logout() }
                                .controlSize(.small)
                        } else if provider.state == "unavailable" || provider.loginStep == .timedOut
                                    || provider.loginStep == .rejected {
                            Button(L10n.t("ts.retry")) { provider.select(.plugin) }
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    if !provider.peers.isEmpty {
                        SettingsRowDivider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.t("ts.devices"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ScrollView {
                                LazyVStack(spacing: 6) {
                                    ForEach(provider.peers) { peer in
                                        HStack(spacing: 8) {
                                            Image(systemName: peer.device.isEmpty ? "desktopcomputer" : "checkmark.shield")
                                                .font(.system(size: 12))
                                                .foregroundStyle(.secondary)
                                            Text(peer.name)
                                                .font(.system(size: 12.5))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                            Text(peer.ip)
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .textSelection(.enabled)
                                            Text(L10n.t(peer.direct ? "ts.direct" : peer.active ? "ts.relay" :
                                                        peer.online ? "ts.online" : "ts.offline"))
                                                .foregroundStyle(.secondary)
                                                .font(.system(size: 11))
                                            Button(L10n.t("ts.use")) { state.chooseTailscalePeer(peer) }
                                                .controlSize(.mini)
                                        }
                                    }
                                }
                            }
                            .frame(height: min(140, CGFloat(provider.peers.count) * 28))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }

                if let manifest = provider.manifest {
                    SettingsRowDivider()
                    HStack(spacing: 8) {
                        Text(L10n.t(provider.installed ? "ts.installed" : "ts.optional"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if provider.busy { ProgressView().controlSize(.small) }
                        if let url = manifest.download, !provider.installed || provider.issue == "verify" {
                            Button(L10n.t("ts.download")) { Task { await provider.install(from: url) } }
                        }
                        if provider.installed {
                            Button(L10n.t("ts.remove")) { confirmRemoval = true }
                        }
                        if !provider.installed || provider.issue == "verify" {
                            Button(L10n.t("ts.import")) {
                                let panel = NSOpenPanel()
                                panel.allowsMultipleSelection = false
                                panel.canChooseDirectories = false
                                if panel.runModal() == .OK, let url = panel.url {
                                    Task { await provider.install(from: url) }
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .confirmationDialog(L10n.t("ts.removeHint"), isPresented: $confirmRemoval, titleVisibility: .visible) {
                        Button(L10n.t("ts.remove"), role: .destructive) { provider.uninstall() }
                    }
                }

                if let issue = provider.issue {
                    SettingsRowDivider()
                    Text(L10n.t("ts." + issue))
                        .foregroundStyle(.orange)
                        .font(.system(size: 11.5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
            }
            .onDisappear { provider.cancelLoginOpen() }
            .disabled(provider.busy)
        }
    }
}

struct TailPeerMenu: View {
    @ObservedObject var provider: TailscaleProvider
    let choose: (TailPeer) -> Void

    var body: some View {
        if !provider.peers.isEmpty {
            Menu {
                ForEach(provider.peers) { peer in
                    Button("\(peer.name) · \(peer.ip)") { choose(peer) }
                }
            } label: {
                Text("Tailscale").font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}
