import AppKit
import SwiftUI

// ============================================================================
// Native macOS System Settings Inset Grouped Primitives
// ============================================================================

struct SettingsSectionCard<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    init(
        title: String,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.trailing = trailing
        self.content = content
    }

    init(
        title: String,
        @ViewBuilder content: @escaping () -> Content
    ) where Trailing == EmptyView {
        self.title = title
        self.trailing = { EmptyView() }
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 4)

            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
                )
        }
    }
}

struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

struct SettingsToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

struct SettingsRowDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 14)
    }
}

// ============================================================================
// TAB 4: 安全与权限 (System Permissions + Privacy & Auto-Unlock + Trusted Devices)
// ============================================================================

struct SecurityAndPermissionsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var lang = AppLanguageManager.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 1. System Permissions
                SettingsSectionCard(
                    title: L10n.t("settings.perms_group"),
                    trailing: {
                        Button(L10n.t("settings.recheck_btn")) {
                            state.refreshPermission()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                    }
                ) {
                    VStack(spacing: 0) {
                        permissionRow(
                            ok: state.hasEffectiveScreenRecordingPermission,
                            title: L10n.t("settings.perm_screen"),
                            onGrant: { state.openScreenRecordingSettings() }
                        )
                        SettingsRowDivider()
                        permissionRow(
                            ok: state.hasDirectCapturePermission,
                            title: L10n.t("settings.perm_direct"),
                            onGrant: { Task { await state.checkDirectCapturePermission() } }
                        )
                        SettingsRowDivider()
                        permissionRow(
                            ok: state.hasAccessibilityPermission,
                            title: L10n.t("settings.perm_ax"),
                            onGrant: { state.openAccessibilitySettings() }
                        )
                    }
                }

                // 2. Privacy & Lock Screen
                SettingsSectionCard(title: L10n.t("settings.privacy_lock_group")) {
                    VStack(spacing: 0) {
                        SettingsToggleRow(
                            title: L10n.t("settings.lan_discoverable"),
                            subtitle: L10n.t("settings.lan_discoverable_desc"),
                            isOn: Binding(
                                get: { state.lanDiscoverable },
                                set: { state.setLanDiscoverable($0) }
                            )
                        )
                        SettingsRowDivider()
                        SettingsToggleRow(
                            title: L10n.t("settings.allow_privacy_black_screen"),
                            isOn: $state.allowPrivacyBlackScreen
                        )
                        SettingsRowDivider()
                        SettingsToggleRow(
                            title: L10n.t("settings.lock_on_disconnect"),
                            isOn: $state.lockScreenOnDisconnect
                        )
                        SettingsRowDivider()
                        MacAutoUnlockSettingsSection(state: state)
                    }
                }

                // 3. Trusted Devices Whitelist
                SettingsSectionCard(title: L10n.f("settings.trusted_group", state.trustedPeers.count)) {
                    if state.trustedPeers.isEmpty {
                        Text(L10n.t("settings.trusted_empty"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(state.trustedPeers.enumerated()), id: \.element.id) { index, peer in
                                if index > 0 {
                                    SettingsRowDivider()
                                }
                                HStack(spacing: 10) {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.green)
                                    Text(peer.device_name)
                                        .font(.system(size: 13, weight: .medium))
                                    if !peer.device_code.isEmpty {
                                        Text(peer.formattedCode)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if state.autoUnlockEnabled && peer.allow_inbound {
                                        Toggle(L10n.t("settings.peer_auto_unlock"), isOn: Binding(
                                            get: { peer.allow_auto_unlock },
                                            set: { state.setPeerAutoUnlock(peer, allowed: $0) }
                                        ))
                                        .font(.system(size: 11.5))
                                        .toggleStyle(.switch)
                                        .controlSize(.mini)
                                    }
                                    Button(L10n.t("settings.revoke_trust")) {
                                        state.revokeTrustedPeer(peer)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 600, alignment: .leading)
            .padding(22)
        }
    }

    private func permissionRow(ok: Bool, title: String, onGrant: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 13))
            Spacer()
            if ok {
                Text(L10n.t("settings.perm_authorized"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.green)
            } else {
                Button(L10n.t("settings.grant_btn"), action: onGrant)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// ============================================================================
// TAB 6: 设置 (Scoped Native macOS System Settings Panes)
// ============================================================================

enum SettingsPageScope: Equatable {
    case all
    case general
    case media
    case synergy
}

struct GeneralSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var lang = AppLanguageManager.shared
    var scope: SettingsPageScope = .all

    private func shows(_ target: SettingsPageScope) -> Bool {
        scope == .all || scope == target
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 1. 常规：显示语言 + 启动与后台 + 软件更新
                if shows(.general) {
                    SettingsSectionCard(title: L10n.t("lang.section_title")) {
                        SettingsRow(title: L10n.t("lang.label")) {
                            Picker("", selection: $lang.selection) {
                                ForEach(AppLanguage.allCases) { option in
                                    Text(option.displayName).tag(option)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: 200)
                        }
                    }

                    SettingsSectionCard(title: L10n.t("settings.startup_group")) {
                        VStack(spacing: 0) {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.t("settings.launch_at_login"))
                                        .font(.system(size: 13))
                                    if state.launchAtLoginRequiresApproval {
                                        Text(L10n.t("settings.launch_at_login_approval_hint"))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.orange)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer()
                                if state.launchAtLoginRequiresApproval {
                                    Button(L10n.t("settings.open_login_items_btn")) {
                                        state.openLoginItemsSettings()
                                    }
                                    .controlSize(.small)
                                }
                                Toggle("", isOn: Binding(
                                    get: { state.launchAtLogin },
                                    set: { state.setLaunchAtLogin($0) }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.auto_start_host"),
                                isOn: $state.autoStartHostOnLaunch
                            )

                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.show_menubar_icon"),
                                isOn: Binding(
                                    get: { state.showMenuBarIcon },
                                    set: { state.setShowMenuBarIcon($0) }
                                )
                            )

                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.hide_dock_in_bg"),
                                subtitle: L10n.t("settings.menubar_dock_hint"),
                                isOn: Binding(
                                    get: { state.hideDockInBackground },
                                    set: { state.setHideDockInBackground($0) }
                                )
                            )
                        }
                    }
                    .onAppear {
                        state.refreshLaunchAtLoginStatus()
                    }

                    SettingsSectionCard(title: L10n.t("settings.update_group")) {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(L10n.f("settings.current_version", AppVersion.display))
                                            .font(.system(size: 13, weight: .medium))
                                        if AppVersion.isBeta {
                                            BetaVersionTag(compact: true)
                                        }
                                    }
                                    Text(state.updater.statusSummary)
                                        .font(.system(size: 11))
                                        .foregroundStyle(state.updater.hasAvailableUpdate ? .orange : .secondary)
                                }
                                Spacer()
                                if state.updater.releaseInfo != nil {
                                    Button(state.updater.hasAvailableUpdate ? L10n.t("settings.view_update_btn") : L10n.t("settings.view_notes_btn")) {
                                        state.updater.showingUpdateSheet = true
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                Button(state.updater.isChecking ? L10n.t("settings.checking_btn") : L10n.t("settings.check_now_btn")) {
                                    Task { await state.updater.checkForUpdates(manual: true) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(state.updater.isChecking)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            SettingsRowDivider()
                            SettingsRow(title: L10n.t("settings.auto_check_policy")) {
                                Picker("", selection: $state.updater.policy) {
                                    ForEach(UpdateCheckPolicy.allCases) { p in
                                        Text(p.label).tag(p)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .frame(width: 210)
                            }

                            SettingsRowDivider()
                            SettingsRow(title: L10n.t("settings.update_channel")) {
                                Picker("", selection: $state.updater.channel) {
                                    ForEach(UpdateChannel.allCases) { ch in
                                        Text(ch.label).tag(ch)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .frame(width: 210)
                            }
                        }
                    }
                }

                // 2. 画面与音频：画质与采集模式 + 远端音频
                if shows(.media) {
                    SettingsSectionCard(title: L10n.t("settings.video_group")) {
                        VStack(spacing: 0) {
                            SettingsRow(
                                title: L10n.t("settings.default_quality"),
                                subtitle: state.defaultQualityMode.detailLabel
                            ) {
                                Picker("", selection: $state.defaultQualityMode) {
                                    ForEach(StreamQualityMode.allCases) { mode in
                                        Text(mode.shortLabel).tag(mode)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .frame(width: 210)
                            }

                            SettingsRowDivider()
                            SettingsRow(title: L10n.t("settings.max_fps")) {
                                Picker("", selection: $state.targetFPS) {
                                    Text(L10n.t("settings.fps_30")).tag(30)
                                    Text(L10n.t("settings.fps_45")).tag(45)
                                    Text(L10n.t("settings.fps_60")).tag(60)
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                .frame(width: 210)
                            }

                            SettingsRowDivider()
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    Text(L10n.t("settings.capture_scheme"))
                                        .font(.system(size: 13))
                                    Spacer()
                                    if state.effectiveUseVirtualDisplay {
                                        Button(L10n.t("settings.return_main_display")) {
                                            state.returnWindowsToMainDisplay()
                                        }
                                        .controlSize(.small)
                                    }
                                    Picker("", selection: $state.captureScheme) {
                                        ForEach(AppState.CaptureScheme.allCases) { scheme in
                                            Text(scheme.label).tag(scheme)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    .frame(width: 210)
                                }
                                if state.captureScheme == .virtualDisplay {
                                    Text(
                                        state.isVirtualDisplayFallbackForWan
                                            ? L10n.t("settings.scheme_virtual_wan_fallback_hint")
                                            : L10n.t("settings.scheme_virtual_lan_only_hint")
                                    )
                                    .font(.system(size: 11))
                                    .foregroundStyle(state.isVirtualDisplayFallbackForWan ? Color.orange : Color.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.dyn_res"),
                                isOn: $state.dynamicResolutionBoost
                            )

                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.debug_hud"),
                                isOn: $state.showDebugHUD
                            )
                        }
                    }

                    SettingsSectionCard(title: L10n.t("settings.audio_group")) {
                        VStack(spacing: 0) {
                            SettingsToggleRow(
                                title: L10n.t("settings.remote_audio"),
                                isOn: $state.remoteAudioEnabled
                            )
                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.mute_host"),
                                isOn: $state.muteHostAudioDuringRemote
                            )
                            .disabled(!state.remoteAudioEnabled)
                            .opacity(state.remoteAudioEnabled ? 1 : 0.45)
                        }
                    }
                }

                // 3. 协同与键鼠：剪贴板与通知 + 键鼠交互与电源
                if shows(.synergy) {
                    SettingsSectionCard(title: L10n.t("settings.clipboard_group")) {
                        VStack(spacing: 0) {
                            SettingsToggleRow(
                                title: L10n.t("settings.clipboard_sync"),
                                isOn: $state.clipboardSyncEnabled
                            )
                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.notif_sync"),
                                isOn: $state.notificationSyncEnabled
                            )
                        }
                    }

                    SettingsSectionCard(title: L10n.t("settings.input_power_group")) {
                        VStack(spacing: 0) {
                            SettingsToggleRow(
                                title: L10n.t("settings.silent_click"),
                                isOn: $state.silentClickMode
                            )
                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.hover_cursor"),
                                isOn: $state.hoverCursorSync
                            )
                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.prevent_sleep"),
                                isOn: $state.preventDisplaySleep
                            )
                        }
                    }
                }

                // Standalone fallback (legacy WorkspaceBodyView): include privacy & Tailscale when scope == .all
                if scope == .all {
                    SettingsSectionCard(title: L10n.t("settings.privacy_lock_group")) {
                        VStack(spacing: 0) {
                            SettingsToggleRow(
                                title: L10n.t("settings.lan_discoverable"),
                                subtitle: L10n.t("settings.lan_discoverable_desc"),
                                isOn: Binding(
                                    get: { state.lanDiscoverable },
                                    set: { state.setLanDiscoverable($0) }
                                )
                            )
                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.allow_privacy_black_screen"),
                                isOn: $state.allowPrivacyBlackScreen
                            )
                            SettingsRowDivider()
                            SettingsToggleRow(
                                title: L10n.t("settings.lock_on_disconnect"),
                                isOn: $state.lockScreenOnDisconnect
                            )
                            SettingsRowDivider()
                            MacAutoUnlockSettingsSection(state: state)
                        }
                    }

                    TailscaleSettings(state: state, provider: state.tailscale)
                }
            }
            .frame(maxWidth: 600, alignment: .leading)
            .padding(22)
        }
    }
}

// ============================================================================
// TAB 5: 网络与日志 (Tailscale + 5-Layer WAN Config + Collapsible Self-Host + Console)
// ============================================================================

struct NetworkAndLogsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var lang = AppLanguageManager.shared
    @State private var copiedDeployPrompt = false
    @State private var selfHostExpanded = false
    // Connect and diagnostic actions also save their WAN configuration. Keep the
    // opt-in out of those requests until the user explicitly saves this page.
    @State private var directInterfaceDraft: Bool?
    @State private var crossSubnetLanDraft: Bool?

    static let githubRepoURL = "https://github.com/appdev/SoloPane"
    static var selfHostAIPrompt: String {
        L10n.t("net.selfhost_prompt")
    }

    private func copyPrompt(andOpenGitHub: Bool) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.selfHostAIPrompt, forType: .string)
        copiedDeployPrompt = true
        if andOpenGitHub, let url = URL(string: Self.githubRepoURL) {
            NSWorkspace.shared.open(url)
            state.statusLog = L10n.t("log.selfhost_copied_open")
        } else {
            state.statusLog = L10n.t("log.selfhost_copied_only")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            copiedDeployPrompt = false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 1. Tailscale Direct Plugin
                TailscaleSettings(state: state, provider: state.tailscale)

                // 2. 5-Layer WAN Configuration
                SettingsSectionCard(title: L10n.t("net.config_group")) {
                    VStack(spacing: 0) {
                        SettingsRow(title: L10n.t("net.coord_label")) {
                            TextField("https://openuu.1kb.ren", text: $state.wanCoordURL)
                                .font(.system(size: 12, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 280)
                        }
                        SettingsRowDivider()
                        SettingsRow(title: L10n.t("net.relay_label")) {
                            TextField("https://openuu-relay.1kb.ren", text: $state.wanRelayURL)
                                .font(.system(size: 12, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 280)
                        }
                        SettingsRowDivider()
                        SettingsRow(title: L10n.t("net.token_label")) {
                            TextField(L10n.t("net.token_placeholder"), text: $state.wanRelayAuthToken)
                                .font(.system(size: 12, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 280)
                        }
                        SettingsRowDivider()
                        SettingsToggleRow(
                            title: L10n.t("net.direct_interface"),
                            subtitle: L10n.t("net.direct_interface_hint"),
                            isOn: Binding(
                                get: { directInterfaceDraft ?? state.wanAllowDirectInterface },
                                set: { directInterfaceDraft = $0 }
                            )
                        )
                        SettingsRowDivider()
                        SettingsToggleRow(
                            title: L10n.t("net.cross_subnet_lan"),
                            subtitle: L10n.t("net.cross_subnet_lan_hint"),
                            isOn: Binding(
                                get: { crossSubnetLanDraft ?? state.wanAllowCrossSubnetLan },
                                set: { crossSubnetLanDraft = $0 }
                            )
                        )
                        SettingsRowDivider()
                        SettingsToggleRow(
                            title: L10n.t("net.public_fallback"),
                            isOn: $state.wanEnablePublicFallback
                        )
                        SettingsRowDivider()
                        SettingsToggleRow(
                            title: L10n.t("net.insecure_tls"),
                            isOn: $state.wanAllowInsecureTLS
                        )
                        SettingsRowDivider()
                        HStack(spacing: 10) {
                            Spacer()
                            Button(L10n.t("net.use_public_btn")) {
                                state.wanCoordURL = "https://openuu.1kb.ren"
                                state.wanRelayURL = "https://openuu-relay.1kb.ren"
                                state.wanRelayAuthToken = AppState.defaultRelayToken
                                state.wanEnablePublicFallback = true
                                state.wanAllowInsecureTLS = false
                                if state.saveWanSettings() {
                                    directInterfaceDraft = nil
                                    crossSubnetLanDraft = nil
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button(L10n.t("net.save_btn")) {
                                if state.saveWanSettings(
                                    allowDirectInterface: directInterfaceDraft,
                                    allowCrossSubnetLan: crossSubnetLanDraft
                                ) {
                                    directInterfaceDraft = nil
                                    crossSubnetLanDraft = nil
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }

                // 3. Self-Host AI Deploy Prompt (Collapsed by default for clean visual hierarchy)
                SettingsSectionCard(
                    title: L10n.t("net.selfhost_title"),
                    trailing: {
                        HStack(spacing: 8) {
                            if copiedDeployPrompt {
                                Text(L10n.t("net.selfhost_copied"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.green)
                            }
                            Button(L10n.t("net.copy_prompt_only")) {
                                copyPrompt(andOpenGitHub: false)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11.5))
                            Button(L10n.t("net.copy_prompt_github")) {
                                copyPrompt(andOpenGitHub: true)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                        }
                    }
                ) {
                    DisclosureGroup(isExpanded: $selfHostExpanded) {
                        Button {
                            copyPrompt(andOpenGitHub: true)
                        } label: {
                            ScrollView {
                                Text(Self.selfHostAIPrompt)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                            }
                            .frame(height: 82)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(L10n.f("net.selfhost_help", Self.githubRepoURL))
                        .padding(.top, 8)
                    } label: {
                        Text(L10n.t("net.selfhost_desc"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                // 4. Diagnostic Logs Console
                SettingsSectionCard(
                    title: L10n.t("net.logs_title"),
                    trailing: {
                        HStack(spacing: 6) {
                            Picker(L10n.t("net.log_level_label"), selection: $state.selectedLogLevel) {
                                ForEach(OpenUULogLevel.allCases, id: \.self) { level in
                                    Text(level.label).tag(level)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(width: 112)

                            Button(L10n.t("net.copy_report")) {
                                state.copyDiagnosticLogs()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button(L10n.t("net.open_log_dir")) {
                                state.revealLogFileInFinder()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button(L10n.t("btn.clear")) {
                                state.clearDiagnosticLogs()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                ) {
                    let filteredEntries = state.logEntries.filter { $0.level >= state.selectedLogLevel }
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(filteredEntries) { entry in
                                    Text(entry.formatted)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(
                                            entry.level == .error
                                                ? .red
                                                : (entry.level == .warn ? .orange : (entry.level == .debug ? .secondary : .primary))
                                        )
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(entry.id)
                                }
                            }
                            .padding(10)
                        }
                        .frame(height: 185)
                        .background(Color.black.opacity(0.04))
                        .onChange(of: filteredEntries.last?.id) { _, lastID in
                            if let lastID {
                                proxy.scrollTo(lastID, anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 600, alignment: .leading)
            .padding(22)
        }
    }
}

private struct MacAutoUnlockSettingsSection: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: AutoUnlockCoordinator

    @State private var secretInput: String = ""
    @State private var isWorking: Bool = false
    @State private var isChangingPassword: Bool = false
    @State private var statusText: String = ""
    @State private var statusIsError: Bool = false
    @State private var showUninstallConfirm: Bool = false
    @State private var showAccessibilityGuide: Bool = false

    init(state: AppState) {
        self.state = state
        self.coordinator = state.autoUnlockCoordinator
    }

    private var isConfiguredEnabled: Bool {
        coordinator.helperState == .enabled
            && coordinator.hasSecret
            && state.autoUnlockEnabled
            && !coordinator.isCircuitTripped
    }

    private var isFullyEnabled: Bool {
        isConfiguredEnabled && coordinator.hasPostEventAccess
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("unlock.section_title"))
                        .font(.system(size: 13))
                    Text(L10n.t("unlock.section_desc"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if coordinator.helperState == .adhocBuild {
                Text(L10n.t("unlock.helper_adhoc_build"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            } else if isConfiguredEnabled && !isChangingPassword {
                if isFullyEnabled {
                    let ver = coordinator.installedHelperVersion.isEmpty ? "-" : coordinator.installedHelperVersion
                    let dateText = state.unlockSecretVerifiedAt.isEmpty ? "-" : state.unlockSecretVerifiedAt
                    Text(L10n.f("unlock.status_enabled_detail", ver, dateText))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.green)
                } else {
                    HStack(spacing: 8) {
                        Text(L10n.t("unlock.status_needs_accessibility"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.orange)
                        Spacer()
                        Button(L10n.t("unlock.btn_grant_access")) {
                            openAccessibilityGuide()
                        }
                        .controlSize(.small)
                    }
                }

                VStack(spacing: 6) {
                    HStack {
                        Text(L10n.t("unlock.relock_on_disconnect"))
                            .font(.system(size: 12))
                        Spacer()
                        Toggle("", isOn: $state.relockAfterAutoUnlock)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    HStack {
                        Text(L10n.t("unlock.privacy_after_unlock"))
                            .font(.system(size: 12))
                        Spacer()
                        Toggle("", isOn: $state.privacyScreenOnAutoUnlock)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                }
                .padding(.top, 2)
                .disabled(isWorking)

                HStack(spacing: 14) {
                    Button(L10n.t("unlock.btn_change_password")) {
                        statusText = ""
                        statusIsError = false
                        isChangingPassword = true
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.accentColor)
                    .disabled(isWorking)

                    Button(L10n.t("unlock.btn_disable_uninstall")) {
                        showUninstallConfirm = true
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                    .font(.system(size: 11.5))
                    .disabled(isWorking)
                }
            } else {
                if coordinator.isCircuitTripped {
                    Text(L10n.t("unlock.status_circuit_tripped"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                } else if coordinator.helperState == .needsUpdate {
                    Text(L10n.t("unlock.status_needs_update"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 8) {
                    SecureField(L10n.t("unlock.secret_placeholder"), text: $secretInput)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isWorking)
                    Button(isWorking ? L10n.t("unlock.status_enabling") : L10n.t("unlock.btn_enable")) {
                        Task { await runOneStepEnable() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isWorking)
                    if isChangingPassword {
                        Button(L10n.t("btn.cancel")) {
                            secretInput = ""
                            statusText = ""
                            statusIsError = false
                            isChangingPassword = false
                        }
                        .controlSize(.small)
                        .disabled(isWorking)
                    }
                }

                if !statusText.isEmpty {
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusIsError ? .red : .secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .opacity(coordinator.helperState == .adhocBuild ? 0.65 : 1.0)
        .onAppear { coordinator.refreshHelperState() }
        .sheet(isPresented: $showAccessibilityGuide) {
            UnlockHelperAccessibilitySheet(coordinator: coordinator)
        }
        .alert(L10n.t("unlock.confirm_uninstall_title"), isPresented: $showUninstallConfirm) {
            Button(L10n.t("unlock.btn_disable_uninstall"), role: .destructive) {
                Task { await runUninstall() }
            }
            Button(L10n.t("btn.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t("unlock.confirm_uninstall_body"))
        }
    }

    private func openAccessibilityGuide() {
        showAccessibilityGuide = true
        Task { _ = await coordinator.requestHelperAccessibility() }
    }

    private func runOneStepEnable() async {
        guard !secretInput.isEmpty else {
            statusIsError = true
            statusText = L10n.t("unlock.err_empty")
            return
        }
        isWorking = true
        statusText = ""
        statusIsError = false
        let (ok, err) = await coordinator.enable(password: secretInput)
        isWorking = false

        if ok {
            secretInput = ""
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd"
            state.unlockSecretVerifiedAt = fmt.string(from: Date())
            state.autoUnlockEnabled = true
            isChangingPassword = false
            statusText = ""
            statusIsError = false
            if err == "needs_accessibility" {
                openAccessibilityGuide()
            }
        } else if err == "cancelled" {
            // User dismissed the system admin dialog: restore cleanly with no error banner.
            statusText = ""
            statusIsError = false
        } else {
            statusIsError = true
            switch err {
            case "wrong_secret":
                statusText = L10n.t("unlock.err_wrong_password")
            case "needs_move_to_applications":
                statusText = L10n.t("unlock.err_needs_move_to_applications")
            default:
                statusText = L10n.f("unlock.err_save_failed", err)
            }
        }
    }

    private func runUninstall() async {
        isWorking = true
        let (ok, err) = await coordinator.uninstallHelper()
        isWorking = false
        if ok {
            state.autoUnlockEnabled = false
            state.unlockSecretVerifiedAt = ""
            isChangingPassword = false
            statusText = ""
            statusIsError = false
        } else if err != "cancelled" {
            statusIsError = true
            statusText = L10n.f("unlock.err_save_failed", err)
        }
    }
}

private struct UnlockHelperAccessibilitySheet: View {
    @ObservedObject var coordinator: AutoUnlockCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var copied: Bool = false
    @State private var grantedShown: Bool = false

    private let helperPath = HelperInstallScript.helperInstallPath

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "lock.shield")
                .font(.system(size: 32))
                .foregroundStyle(.orange)

            Text(L10n.t("unlock.access_title"))
                .font(.system(size: 15, weight: .semibold))

            Text(L10n.t("unlock.access_body"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(helperPath)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button(copied ? L10n.t("unlock.access_copied") : L10n.t("unlock.access_btn_copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(helperPath, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("unlock.access_step1"))
                Text(L10n.t("unlock.access_step2"))
                Text(L10n.t("unlock.access_step3"))
            }
            .font(.system(size: 12))
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if grantedShown {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(L10n.t("unlock.access_granted"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.green)
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("unlock.access_waiting"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)

            HStack {
                Button(L10n.t("unlock.access_btn_later")) {
                    dismiss()
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(L10n.t("unlock.access_btn_reveal")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: helperPath)])
                }

                Button(L10n.t("unlock.access_btn_open_settings")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 440)
        .task {
            while !Task.isCancelled {
                let granted = await coordinator.pollHelperAccessibility()
                if granted {
                    grantedShown = true
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    if !Task.isCancelled {
                        dismiss()
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}
