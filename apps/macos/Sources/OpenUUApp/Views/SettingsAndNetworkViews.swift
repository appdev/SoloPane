import AppKit
import SwiftUI

// ============================================================================
// TAB 4: 安全与权限 (System Permissions + Trusted Devices)
// ============================================================================

struct SecurityAndPermissionsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var lang = AppLanguageManager.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 1. System Permissions
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        permissionRow(
                            ok: state.hasEffectiveScreenRecordingPermission,
                            title: L10n.t("settings.perm_screen"),
                            onGrant: {
                                state.openScreenRecordingSettings()
                            }
                        )
                        Divider()
                        permissionRow(
                            ok: state.hasDirectCapturePermission,
                            title: L10n.t("settings.perm_direct"),
                            onGrant: {
                                Task { await state.checkDirectCapturePermission() }
                            }
                        )
                        Divider()
                        permissionRow(
                            ok: state.hasAccessibilityPermission,
                            title: L10n.t("settings.perm_ax"),
                            onGrant: {
                                state.openAccessibilitySettings()
                            }
                        )
                    }
                    .padding(10)
                } label: {
                    HStack {
                        Text(L10n.t("settings.perms_group"))
                        Spacer()
                        Button(L10n.t("settings.recheck_btn")) {
                            state.refreshPermission()
                        }
                        .controlSize(.mini)
                    }
                }

                // 2. Trusted Devices Whitelist
                GroupBox(L10n.f("settings.trusted_group", state.trustedPeers.count)) {
                    if state.trustedPeers.isEmpty {
                        Text(L10n.t("settings.trusted_empty"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(state.trustedPeers) { peer in
                                HStack {
                                    Image(systemName: "checkmark.seal.fill")
                                        .foregroundStyle(.green)
                                    Text(peer.device_name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    if !peer.device_code.isEmpty {
                                        Text("(\(peer.formattedCode))")
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(L10n.t("settings.revoke_trust")) {
                                        state.revokeTrustedPeer(peer)
                                    }
                                    .controlSize(.mini)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .padding(22)
        }
    }

    private func permissionRow(ok: Bool, title: String, onGrant: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
            Text(L10n.f("settings.perm_status_row", title, ok ? L10n.t("settings.perm_authorized") : L10n.t("settings.perm_unauthorized")))
                .font(.system(size: 12.5))
            Spacer()
            if !ok {
                Button(L10n.t("settings.grant_btn"), action: onGrant)
                    .controlSize(.small)
            }
        }
    }
}

// ============================================================================
// TAB 6: 设置 (Categorized: General / Display & Audio / Sync & Input / Privacy & Lock / Network & Updates)
// ============================================================================

private enum SettingsCategory: String, CaseIterable, Identifiable {
    case all
    case general
    case media
    case synergy
    case privacy
    case networkUpdate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return L10n.t("settings.cat_all")
        case .general: return L10n.t("settings.cat_general")
        case .media: return L10n.t("settings.cat_media")
        case .synergy: return L10n.t("settings.cat_synergy")
        case .privacy: return L10n.t("settings.cat_privacy")
        case .networkUpdate: return L10n.t("settings.cat_network_update")
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .general: return "gearshape"
        case .media: return "display"
        case .synergy: return "doc.on.clipboard"
        case .privacy: return "lock.shield"
        case .networkUpdate: return "network"
        }
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var lang = AppLanguageManager.shared
    @State private var selectedCategory: SettingsCategory = .all

    private func shows(_ category: SettingsCategory) -> Bool {
        selectedCategory == .all || selectedCategory == category
    }

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 12.5, weight: .semibold))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top category filter bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SettingsCategory.allCases) { category in
                        let isSelected = selectedCategory == category
                        Button {
                            selectedCategory = category
                        } label: {
                            Label(category.title, systemImage: category.systemImage)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
                                )
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
            }
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // ============================================================
                    // 1. 常规：显示语言 + 开机启动与后台常驻
                    // ============================================================
                    if shows(.general) {
                        GroupBox {
                            HStack {
                                Text(L10n.t("lang.label"))
                                    .frame(width: 128, alignment: .leading)
                                Picker("", selection: $lang.selection) {
                                    ForEach(AppLanguage.allCases) { option in
                                        Text(option.displayName).tag(option)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .frame(width: 240, alignment: .leading)
                                Spacer()
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("lang.section_title"), systemImage: "globe")
                        }

                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Toggle(
                                        L10n.t("settings.launch_at_login"),
                                        isOn: Binding(
                                            get: { state.launchAtLogin },
                                            set: { state.setLaunchAtLogin($0) }
                                        )
                                    )
                                    .toggleStyle(.checkbox)
                                    Spacer()
                                    if state.launchAtLoginRequiresApproval {
                                        Button(L10n.t("settings.open_login_items_btn")) {
                                            state.openLoginItemsSettings()
                                        }
                                        .controlSize(.small)
                                    }
                                }

                                if state.launchAtLoginRequiresApproval {
                                    Text(L10n.t("settings.launch_at_login_approval_hint"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.orange)
                                }

                                Toggle(L10n.t("settings.auto_start_host"), isOn: $state.autoStartHostOnLaunch)
                                    .toggleStyle(.checkbox)

                                Divider()
                                    .padding(.vertical, 2)

                                Toggle(
                                    L10n.t("settings.show_menubar_icon"),
                                    isOn: Binding(
                                        get: { state.showMenuBarIcon },
                                        set: { state.setShowMenuBarIcon($0) }
                                    )
                                )
                                .toggleStyle(.checkbox)

                                Toggle(
                                    L10n.t("settings.hide_dock_in_bg"),
                                    isOn: Binding(
                                        get: { state.hideDockInBackground },
                                        set: { state.setHideDockInBackground($0) }
                                    )
                                )
                                .toggleStyle(.checkbox)

                                Text(L10n.t("settings.menubar_dock_hint"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.startup_group"), systemImage: "power")
                        }
                        .onAppear {
                            state.refreshLaunchAtLoginStatus()
                        }
                    }

                    // ============================================================
                    // 2. 画面与音频：画质与采集模式 + 远端音频
                    // ============================================================
                    if shows(.media) {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text(L10n.t("settings.default_quality"))
                                        .frame(width: 128, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Picker("", selection: $state.defaultQualityMode) {
                                            ForEach(StreamQualityMode.allCases) { mode in
                                                Text(mode.shortLabel).tag(mode)
                                            }
                                        }
                                        .labelsHidden()
                                        .pickerStyle(.menu)
                                        .frame(maxWidth: 420)
                                        Text(state.defaultQualityMode.detailLabel)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }

                                HStack {
                                    Text(L10n.t("settings.max_fps"))
                                        .frame(width: 128, alignment: .leading)
                                    Picker("", selection: $state.targetFPS) {
                                        Text(L10n.t("settings.fps_30")).tag(30)
                                        Text(L10n.t("settings.fps_45")).tag(45)
                                        Text(L10n.t("settings.fps_60")).tag(60)
                                    }
                                    .pickerStyle(.segmented)
                                    .frame(maxWidth: 420)
                                    Spacer()
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(L10n.t("settings.capture_scheme"))
                                            .frame(width: 128, alignment: .leading)
                                        Picker("", selection: $state.captureScheme) {
                                            ForEach(AppState.CaptureScheme.allCases) { scheme in
                                                Text(scheme.label).tag(scheme)
                                            }
                                        }
                                        .labelsHidden()
                                        if state.effectiveUseVirtualDisplay {
                                            Button(L10n.t("settings.return_main_display")) {
                                                state.returnWindowsToMainDisplay()
                                            }
                                            .controlSize(.small)
                                        }
                                    }
                                    if state.captureScheme == .virtualDisplay {
                                        Text(
                                            state.isVirtualDisplayFallbackForWan
                                                ? L10n.t("settings.scheme_virtual_wan_fallback_hint")
                                                : L10n.t("settings.scheme_virtual_lan_only_hint")
                                        )
                                        .font(.system(size: 11))
                                        .foregroundStyle(state.isVirtualDisplayFallbackForWan ? Color.orange : Color.secondary)
                                        .padding(.leading, 132)
                                    }
                                }

                                Divider()
                                    .padding(.vertical, 2)

                                Toggle(L10n.t("settings.dyn_res"), isOn: $state.dynamicResolutionBoost)
                                    .toggleStyle(.checkbox)
                                Toggle(L10n.t("settings.debug_hud"), isOn: $state.showDebugHUD)
                                    .toggleStyle(.checkbox)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.video_group"), systemImage: "display")
                        }

                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle(L10n.t("settings.remote_audio"), isOn: $state.remoteAudioEnabled)
                                    .toggleStyle(.checkbox)
                                Toggle(L10n.t("settings.mute_host"), isOn: $state.muteHostAudioDuringRemote)
                                    .toggleStyle(.checkbox)
                                    .disabled(!state.remoteAudioEnabled)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.audio_group"), systemImage: "speaker.wave.2")
                        }
                    }

                    // ============================================================
                    // 3. 协同与键鼠：剪贴板与通知协同 + 键鼠交互与电源
                    // ============================================================
                    if shows(.synergy) {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle(L10n.t("settings.clipboard_sync"), isOn: $state.clipboardSyncEnabled)
                                    .toggleStyle(.checkbox)
                                Toggle(L10n.t("settings.notif_sync"), isOn: $state.notificationSyncEnabled)
                                    .toggleStyle(.checkbox)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.clipboard_group"), systemImage: "doc.on.clipboard")
                        }

                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle(L10n.t("settings.silent_click"), isOn: $state.silentClickMode)
                                    .toggleStyle(.checkbox)
                                Toggle(L10n.t("settings.hover_cursor"), isOn: $state.hoverCursorSync)
                                    .toggleStyle(.checkbox)
                                Toggle(L10n.t("settings.prevent_sleep"), isOn: $state.preventDisplaySleep)
                                    .toggleStyle(.checkbox)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.input_power_group"), systemImage: "cursorarrow.click.2")
                        }
                    }

                    // ============================================================
                    // 4. 隐私与锁屏：隐私黑屏 + 断开锁屏 + 锁屏自动解锁
                    // ============================================================
                    if shows(.privacy) {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle(L10n.t("settings.allow_privacy_black_screen"), isOn: $state.allowPrivacyBlackScreen)
                                    .toggleStyle(.checkbox)
                                Toggle(L10n.t("settings.lock_on_disconnect"), isOn: $state.lockScreenOnDisconnect)
                                    .toggleStyle(.checkbox)

                                Divider()
                                    .padding(.vertical, 2)

                                MacAutoUnlockSettingsSection(state: state)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.privacy_lock_group"), systemImage: "lock.shield")
                        }
                    }

                    // ============================================================
                    // 5. 网络与更新：Tailscale 直连插件 + 软件版本与自动更新
                    // ============================================================
                    if shows(.networkUpdate) {
                        TailscaleSettings(state: state, provider: state.tailscale)

                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 6) {
                                    Text(L10n.f("settings.current_version", AppVersion.display))
                                        .font(.system(size: 12.5, weight: .semibold))
                                    if AppVersion.isBeta {
                                        BetaVersionTag()
                                    }
                                    Text("·  \(state.updater.statusSummary)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(state.updater.hasAvailableUpdate ? .orange : .secondary)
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

                                HStack {
                                    Text(L10n.t("settings.auto_check_policy"))
                                        .frame(width: 128, alignment: .leading)
                                    Picker("", selection: $state.updater.policy) {
                                        ForEach(UpdateCheckPolicy.allCases) { p in
                                            Text(p.label).tag(p)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: 320)
                                    Spacer()
                                }

                                HStack {
                                    Text(L10n.t("settings.update_channel"))
                                        .frame(width: 128, alignment: .leading)
                                    Picker("", selection: $state.updater.channel) {
                                        ForEach(UpdateChannel.allCases) { ch in
                                            Text(ch.label).tag(ch)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: 320)
                                    Spacer()
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            sectionHeader(L10n.t("settings.update_group"), systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                }
                .padding(22)
            }
        }
    }
}

// ============================================================================
// TAB 4: 网络与日志 (5-Layer WAN Config + Diagnostic Console)
// ============================================================================

struct NetworkAndLogsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var lang = AppLanguageManager.shared
    @State private var copiedDeployPrompt = false
    // Connect and diagnostic actions also save their WAN configuration. Keep the
    // opt-in out of those requests until the user explicitly saves this page.
    @State private var directInterfaceDraft: Bool?
    @State private var crossSubnetLanDraft: Bool?

    static let githubRepoURL = "https://github.com/onekb/OpenUU"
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
        VStack(alignment: .leading, spacing: 12) {
            GroupBox(L10n.t("net.config_group")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L10n.t("net.coord_label"))
                            .frame(width: 144, alignment: .leading)
                        TextField("https://openuu.1kb.ren", text: $state.wanCoordURL)
                            .font(.system(size: 12.5, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text(L10n.t("net.relay_label"))
                            .frame(width: 144, alignment: .leading)
                        TextField("https://openuu-relay.1kb.ren", text: $state.wanRelayURL)
                            .font(.system(size: 12.5, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text(L10n.t("net.token_label"))
                            .frame(width: 144, alignment: .leading)
                        TextField(L10n.t("net.token_placeholder"), text: $state.wanRelayAuthToken)
                            .font(.system(size: 12.5, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle(L10n.t("net.direct_interface"), isOn: Binding(
                            get: { directInterfaceDraft ?? state.wanAllowDirectInterface },
                            set: { directInterfaceDraft = $0 }
                        ))
                        .toggleStyle(.checkbox)
                        Text(L10n.t("net.direct_interface_hint"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle(L10n.t("net.cross_subnet_lan"), isOn: Binding(
                            get: { crossSubnetLanDraft ?? state.wanAllowCrossSubnetLan },
                            set: { crossSubnetLanDraft = $0 }
                        ))
                        .toggleStyle(.checkbox)
                        Text(L10n.t("net.cross_subnet_lan_hint"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                    HStack(spacing: 16) {
                        Toggle(L10n.t("net.public_fallback"), isOn: $state.wanEnablePublicFallback)
                            .toggleStyle(.checkbox)
                        Toggle(L10n.t("net.insecure_tls"), isOn: $state.wanAllowInsecureTLS)
                            .toggleStyle(.checkbox)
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
                }
                .padding(8)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("net.selfhost_desc"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    Button {
                        copyPrompt(andOpenGitHub: true)
                    } label: {
                        ScrollView {
                            Text(Self.selfHostAIPrompt)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(height: 72)
                        .background(Color.accentColor.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(L10n.f("net.selfhost_help", Self.githubRepoURL))
                }
                .padding(6)
            } label: {
                HStack(spacing: 8) {
                    Label(L10n.t("net.selfhost_title"), systemImage: "server.rack")
                        .font(.system(size: 12.5, weight: .semibold))
                    if copiedDeployPrompt {
                        Text(L10n.t("net.selfhost_copied"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    Button(L10n.t("net.copy_prompt_only")) {
                        copyPrompt(andOpenGitHub: false)
                    }
                    .controlSize(.mini)
                    Button(L10n.t("net.copy_prompt_github")) {
                        copyPrompt(andOpenGitHub: true)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                }
            }

            HStack {
                Text(L10n.t("net.logs_title"))
                    .font(.system(size: 13.5, weight: .bold))
                Picker(L10n.t("net.log_level_label"), selection: $state.selectedLogLevel) {
                    ForEach(OpenUULogLevel.allCases, id: \.self) { level in
                        Text(level.label).tag(level)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
                Spacer()
                Button(L10n.t("net.copy_report")) {
                    state.copyDiagnosticLogs()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button(L10n.t("net.open_log_dir")) {
                    state.revealLogFileInFinder()
                }
                .controlSize(.small)
                Button(L10n.t("btn.clear")) {
                    state.clearDiagnosticLogs()
                }
                .controlSize(.small)
            }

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
                    .padding(8)
                }
                .background(Color.black.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onChange(of: filteredEntries.last?.id) { _, lastID in
                    if let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(22)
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
                Text(L10n.t("unlock.section_title"))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            Text(L10n.t("unlock.section_desc"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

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

                HStack(spacing: 16) {
                    Toggle(L10n.t("unlock.relock_on_disconnect"), isOn: $state.relockAfterAutoUnlock)
                        .toggleStyle(.checkbox)
                    Toggle(L10n.t("unlock.privacy_after_unlock"), isOn: $state.privacyScreenOnAutoUnlock)
                        .toggleStyle(.checkbox)
                }
                .disabled(isWorking)

                HStack(spacing: 14) {
                    Button(L10n.t("unlock.btn_change_password")) {
                        statusText = ""
                        statusIsError = false
                        isChangingPassword = true
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11.5))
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
        .padding(10)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8))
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
