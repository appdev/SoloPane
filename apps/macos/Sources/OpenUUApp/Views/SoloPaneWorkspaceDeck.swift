import AppKit
import SwiftUI

// ============================================================================
// SoloPane macOS Native Workspace Deck (Minimal, Adaptive, Zero-Clutter)
// ============================================================================

enum WorkspaceSelection: Equatable, Hashable {
    case device(String)
    case thisMachine
}

enum PreferencesSheetTab: String, CaseIterable, Identifiable {
    case general
    case media
    case synergy
    case security
    case network
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L10n.t("settings.cat_general")
        case .media: return L10n.t("settings.cat_media")
        case .synergy: return L10n.t("settings.cat_synergy")
        case .security: return L10n.t("tab.security_permissions")
        case .network: return L10n.t("tab.network_logs")
        case .diagnostics: return L10n.t("tab.link_diagnostics")
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .media: return "display"
        case .synergy: return "keyboard"
        case .security: return "lock.shield.fill"
        case .network: return "network"
        case .diagnostics: return "waveform.path.ecg"
        }
    }

    var badgeColor: Color {
        switch self {
        case .general: return Color(nsColor: .systemGray)
        case .media: return .blue
        case .synergy: return .indigo
        case .security: return .green
        case .network: return .teal
        case .diagnostics: return .orange
        }
    }

    static var settingsTabs: [PreferencesSheetTab] {
        [.general, .media, .synergy, .security, .network]
    }

    static func from(sidebarTab: SidebarTab) -> PreferencesSheetTab? {
        switch sidebarTab {
        case .generalSettings: return .general
        case .securityPermissions: return .security
        case .linkDiagnostics: return .diagnostics
        case .networkLogs: return .network
        case .remoteHome, .deviceList: return nil
        }
    }
}

struct SoloPaneWorkspaceShell: View {
    @ObservedObject var state: AppState
    @ObservedObject var deviceBook: DeviceBookStore
    @Binding var showingAddDeviceSheet: Bool
    @Binding var editingDevice: ManagedRemoteDevice?

    @State private var selection: WorkspaceSelection = .thisMachine
    @State private var omniQuery: String = ""
    @FocusState private var isOmniFocused: Bool

    @State private var showingQuickConnectSheet = false
    @State private var activePreferencesTab: PreferencesSheetTab?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    private var filteredDevices: [ManagedRemoteDevice] {
        let q = omniQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = deviceBook.devices.sorted { lhs, rhs in
            let lConn = state.sessions[lhs.id]?.phase.isConnected == true
            let rConn = state.sessions[rhs.id]?.phase.isConnected == true
            if lConn != rConn { return lConn }
            let lOn = deviceBook.presenceByID[lhs.id]?.isOnline == true
            let rOn = deviceBook.presenceByID[rhs.id]?.isOnline == true
            if lOn != rOn { return lOn }
            if lhs.isFavorite != rhs.isFavorite { return lhs.isFavorite }
            return lhs.alias.localizedCaseInsensitiveCompare(rhs.alias) == .orderedAscending
        }
        guard !q.isEmpty else { return base }
        let digits = q.replacingOccurrences(of: " ", with: "")
        return base.filter { dev in
            dev.alias.lowercased().contains(q)
                || dev.target.lowercased().replacingOccurrences(of: " ", with: "").contains(digits)
                || dev.notes.lowercased().contains(q)
        }
    }

    /// Ad-hoc active sessions that are not saved in deviceBook yet.
    private var adhocSessions: [RemotePeerSession] {
        let savedIDs = Set(deviceBook.devices.map(\.id))
        return state.connectedSessions.filter { !savedIDs.contains($0.id) }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 248)
                .background(.ultraThinMaterial)

            Divider()

            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    workspaceHeader
                        .frame(height: 54)
                        .padding(.horizontal, 22)

                    Divider()

                    workspaceContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color(nsColor: .windowBackgroundColor))

                if let msg = toastMessage {
                    Text(msg)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.92))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .frame(minWidth: 760, minHeight: 540)
        .ignoresSafeArea(.container, edges: .top)
        .background {
            // Hidden Cmd+K shortcut to focus omnibox
            Button("") { isOmniFocused = true }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
        }
        .onAppear {
            state.handleMainPanelAppear()
            pickInitialSelection()
            if let prefTab = PreferencesSheetTab.from(sidebarTab: state.selectedTab) {
                activePreferencesTab = prefTab
            }
        }
        .onChange(of: state.selectedTab) { _, newTab in
            if let prefTab = PreferencesSheetTab.from(sidebarTab: newTab) {
                activePreferencesTab = prefTab
            }
        }
        .onChange(of: deviceBook.devices.count) { _, _ in
            if case .device(let id) = selection,
               deviceBook.devices.first(where: { $0.id == id }) == nil,
               state.sessions[id] == nil {
                pickInitialSelection()
            }
        }
        .sheet(isPresented: $showingQuickConnectSheet) {
            SoloPaneQuickConnectSheet(
                state: state,
                deviceBook: deviceBook,
                onDismiss: { showingQuickConnectSheet = false },
                onConnected: {
                    showingQuickConnectSheet = false
                    if let first = state.connectedSessions.first {
                        selection = .device(first.id)
                    }
                }
            )
        }
        .sheet(item: $activePreferencesTab, onDismiss: {
            if PreferencesSheetTab.from(sidebarTab: state.selectedTab) != nil {
                state.selectedTab = .remoteHome
            }
        }) { initialTab in
            SoloPanePreferencesSheet(
                state: state,
                deviceBook: deviceBook,
                initialTab: initialTab,
                onAddDevice: { showingAddDeviceSheet = true },
                onClose: { activePreferencesTab = nil }
            )
        }
        .sheet(isPresented: $showingAddDeviceSheet) {
            DeviceEditorSheet(
                existing: nil,
                onSave: { alias, target, port, pw, group, fav, notes in
                    let saved = state.deviceBook.addOrUpdateDevice(
                        alias: alias,
                        target: target,
                        port: port,
                        savedPassword: pw,
                        groupTag: group,
                        isFavorite: fav,
                        notes: notes
                    )
                    selection = .device(saved.id)
                    state.probeAllSavedDevicesNow()
                }
            )
        }
        .sheet(item: $editingDevice) { dev in
            DeviceEditorSheet(
                existing: dev,
                onSave: { alias, target, port, pw, group, fav, notes in
                    let saved = state.deviceBook.addOrUpdateDevice(
                        id: dev.id,
                        alias: alias,
                        target: target,
                        port: port,
                        savedPassword: pw,
                        groupTag: group,
                        isFavorite: fav,
                        notes: notes
                    )
                    if let sess = state.sessions[dev.id] {
                        sess.alias = saved.alias
                        sess.target = saved.target
                        sess.port = saved.port
                    }
                    state.probeAllSavedDevicesNow()
                }
            )
        }
        .sheet(isPresented: $state.showingAntiFraudSheet) {
            HostAntiFraudWarningSheet(state: state)
                .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $state.showingPermissionGuideSheet) {
            HostPermissionGuideSheet(state: state)
        }
        .sheet(isPresented: $state.updater.showingUpdateSheet) {
            SoftwareUpdateSheet(updater: state.updater)
        }
        .sheet(isPresented: $state.communityFeed.showingGroupChatSheet) {
            GroupChatSheet(manager: state.communityFeed)
        }
        .sheet(isPresented: $state.communityFeed.showingAnnouncementsSheet) {
            AnnouncementsSheet(manager: state.communityFeed)
        }
    }

    // MARK: - Sidebar (macOS Native Translucent Material)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Clearance for macOS traffic lights + subtle brand label
            HStack(spacing: 6) {
                Spacer()
                Text(L10n.t("brand.name"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if AppVersion.isBeta {
                    BetaVersionTag(compact: true)
                }
                if state.updater.hasAvailableUpdate, let rel = state.updater.releaseInfo {
                    Button {
                        state.updater.showingUpdateSheet = true
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.f("sidebar.new_version_pill", rel.tagName))
                }
            }
            .padding(.top, 11)
            .padding(.horizontal, 14)
            .padding(.bottom, 2)

            // Unified Search / Quick-Connect Omnibox (⌘K)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("client.target_placeholder"), text: $omniQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isOmniFocused)
                    .onSubmit {
                        handleOmniSubmit()
                    }
                if !omniQuery.isEmpty {
                    Button {
                        omniQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("⌘K")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                        )
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isOmniFocused ? 0.25 : 0.08), lineWidth: 1)
            )
            .padding(.horizontal, 12)

            // Device List & LAN Discovery
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Saved Devices + Active Ad-hoc Sessions
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(L10n.t("tab.device_list"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                showingQuickConnectSheet = true
                            } label: {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.t("client.card_title"))

                            Button {
                                showingAddDeviceSheet = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.t("btn.add_device"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 3)

                        if filteredDevices.isEmpty && adhocSessions.isEmpty {
                            Button {
                                if !omniQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    handleOmniSubmit()
                                } else {
                                    showingQuickConnectSheet = true
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(omniQuery.isEmpty ? L10n.t("devices.empty_title") : L10n.t("home.quick_connect"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                    Text(omniQuery.isEmpty ? L10n.t("devices.add_first") : omniQuery)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color.primary.opacity(0.04))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        } else {
                            ForEach(adhocSessions) { sess in
                                sidebarDeviceRow(
                                    id: sess.id,
                                    title: sess.alias,
                                    subtitle: sess.openWindowCount > 0
                                        ? L10n.f("session.open_windows_count", sess.openWindowCount)
                                        : (sess.linkBadge.isEmpty ? L10n.t("devices.connected") : sess.linkBadge),
                                    isConnected: sess.phase.isConnected,
                                    isConnecting: sess.phase.isConnecting,
                                    isOnline: true
                                )
                            }
                            ForEach(filteredDevices) { dev in
                                let sess = state.sessions[dev.id]
                                let online = deviceBook.presenceByID[dev.id]?.isOnline == true
                                let isConn = sess?.phase.isConnected == true
                                let isConnecting = sess?.phase.isConnecting == true
                                let sub: String = {
                                    if isConn, let s = sess {
                                        if s.openWindowCount > 0 {
                                            return L10n.f("session.open_windows_count", s.openWindowCount)
                                        }
                                        return s.linkBadge.isEmpty ? L10n.t("devices.connected") : s.linkBadge
                                    }
                                    if isConnecting { return L10n.t("client.connecting") }
                                    return dev.formattedTarget
                                }()
                                sidebarDeviceRow(
                                    id: dev.id,
                                    title: dev.alias,
                                    subtitle: sub,
                                    isConnected: isConn,
                                    isConnecting: isConnecting,
                                    isOnline: online
                                )
                            }
                        }
                    }

                    // LAN Discovered Peers (Compact Inline Section)
                    if !state.discoveredPeers.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.t("home.lan_devices"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 3)

                            ForEach(state.discoveredPeers) { peer in
                                Button {
                                    state.connectDiscoveredPeer(peer, autoOpenDesktop: false)
                                    showToast(peer.device_name)
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(Color.accentColor)
                                            .frame(width: 6, height: 6)
                                        Text(peer.device_name)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text("LAN")
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
            }

            // Sidebar Footer: This Machine + Community + Preferences
            VStack(spacing: 0) {
                Divider()
                    .padding(.bottom, 8)

                HStack(spacing: 6) {
                    let isThisSelected = (selection == .thisMachine)
                    Button {
                        selection = .thisMachine
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(state.isHostRunning ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(L10n.t("host.card_title"))
                                    .font(.system(size: 12, weight: isThisSelected ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(state.myFormattedDeviceCode)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isThisSelected ? Color.primary.opacity(0.085) : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        state.communityFeed.showingAnnouncementsSheet = true
                    } label: {
                        Image(systemName: "bell")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("community.announcements"))

                    Button {
                        activePreferencesTab = .general
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("tab.general_settings"))
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
    }

    private func sidebarDeviceRow(
        id: String,
        title: String,
        subtitle: String,
        isConnected: Bool,
        isConnecting: Bool,
        isOnline: Bool
    ) -> some View {
        let isSelected = (selection == .device(id))
        let dotColor: Color = isConnected ? .accentColor : (isConnecting ? .orange : (isOnline ? .green : .secondary.opacity(0.35)))
        return Button {
            selection = .device(id)
            if state.sessions[id] != nil {
                state.selectedSessionID = id
            }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6.5, height: 6.5)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isOnline || isConnected ? .primary : .secondary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.085) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Single-Line Native Top Header

    @ViewBuilder
    private var workspaceHeader: some View {
        switch selection {
        case .thisMachine:
            HStack(spacing: 10) {
                Circle()
                    .fill(state.isHostRunning ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Text(L10n.t("host.card_title"))
                    .font(.system(size: 14.5, weight: .semibold))
                Text(state.isHostRunning ? state.coordStatusText : L10n.t("sidebar.host_stopped"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    if state.isHostRunning {
                        state.toggleHostService()
                    } else {
                        state.requestStartHost()
                    }
                } label: {
                    Text(state.isHostRunning ? L10n.t("btn.turn_off") : L10n.t("host.pill_start"))
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

        case .device(let devID):
            let device = deviceBook.devices.first(where: { $0.id == devID })
            if let sess = state.sessions[devID] {
                SoloPaneObservedDeviceHeader(
                    state: state,
                    deviceBook: deviceBook,
                    devID: devID,
                    device: device,
                    session: sess,
                    editingDevice: $editingDevice,
                    onToast: showToast,
                    onDeleteFallback: pickInitialSelection
                )
            } else {
                SoloPaneStaticDeviceHeader(
                    state: state,
                    deviceBook: deviceBook,
                    devID: devID,
                    device: device,
                    editingDevice: $editingDevice,
                    onToast: showToast,
                    onDeleteFallback: pickInitialSelection
                )
            }
        }
    }

    // MARK: - Main Workspace Content

    @ViewBuilder
    private var workspaceContent: some View {
        switch selection {
        case .thisMachine:
            SoloPaneThisMachineCanvas(state: state, onToast: showToast, onOpenSecurity: {
                activePreferencesTab = .security
            })
        case .device(let devID):
            SoloPaneDeviceCanvas(
                state: state,
                device: deviceBook.devices.first(where: { $0.id == devID }),
                session: state.sessions[devID],
                onToast: showToast
            )
        }
    }

    // MARK: - Helpers

    private func pickInitialSelection() {
        if let active = state.connectedSessions.first {
            selection = .device(active.id)
        } else if let first = deviceBook.devices.first {
            selection = .device(first.id)
        } else {
            selection = .thisMachine
        }
    }

    private func handleOmniSubmit() {
        let trimmed = omniQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let matched = filteredDevices.first {
            selection = .device(matched.id)
            omniQuery = ""
            isOmniFocused = false
            return
        }
        state.quickConnectTarget = trimmed
        showingQuickConnectSheet = true
        omniQuery = ""
        isOmniFocused = false
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            toastMessage = text
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.18)) {
                    toastMessage = nil
                }
            }
        }
    }
}

// ============================================================================
// Device Header (Reacts Live to RemotePeerSession Phase & Link Badge)
// ============================================================================

private struct SoloPaneObservedDeviceHeader: View {
    @ObservedObject var state: AppState
    @ObservedObject var deviceBook: DeviceBookStore
    let devID: String
    let device: ManagedRemoteDevice?
    @ObservedObject var session: RemotePeerSession
    @Binding var editingDevice: ManagedRemoteDevice?
    var onToast: (String) -> Void
    var onDeleteFallback: () -> Void

    var body: some View {
        SoloPaneDeviceHeaderContent(
            state: state,
            deviceBook: deviceBook,
            devID: devID,
            device: device,
            session: session,
            isConnected: session.phase.isConnected,
            isConnecting: session.phase.isConnecting,
            linkBadge: session.linkBadge,
            editingDevice: $editingDevice,
            onToast: onToast,
            onDeleteFallback: onDeleteFallback
        )
    }
}

private struct SoloPaneStaticDeviceHeader: View {
    @ObservedObject var state: AppState
    @ObservedObject var deviceBook: DeviceBookStore
    let devID: String
    let device: ManagedRemoteDevice?
    @Binding var editingDevice: ManagedRemoteDevice?
    var onToast: (String) -> Void
    var onDeleteFallback: () -> Void

    var body: some View {
        SoloPaneDeviceHeaderContent(
            state: state,
            deviceBook: deviceBook,
            devID: devID,
            device: device,
            session: nil,
            isConnected: false,
            isConnecting: false,
            linkBadge: "",
            editingDevice: $editingDevice,
            onToast: onToast,
            onDeleteFallback: onDeleteFallback
        )
    }
}

private struct SoloPaneDeviceHeaderContent: View {
    @ObservedObject var state: AppState
    @ObservedObject var deviceBook: DeviceBookStore
    let devID: String
    let device: ManagedRemoteDevice?
    let session: RemotePeerSession?
    let isConnected: Bool
    let isConnecting: Bool
    let linkBadge: String
    @Binding var editingDevice: ManagedRemoteDevice?
    var onToast: (String) -> Void
    var onDeleteFallback: () -> Void

    var body: some View {
        let isOnline = (deviceBook.presenceByID[devID]?.isOnline == true) || isConnected

        HStack(spacing: 10) {
            Text(device?.alias ?? session?.alias ?? L10n.t("device.remote_window"))
                .font(.system(size: 14.5, weight: .semibold))
                .lineLimit(1)

            let statusText: String = {
                if isConnected { return L10n.t("devices.connected") }
                if isConnecting { return L10n.t("client.connecting") }
                return (deviceBook.presenceByID[devID] ?? .offline).label
            }()
            Text(statusText)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    (isConnected ? Color.accentColor : (isOnline ? Color.green : Color.secondary)).opacity(0.13)
                )
                .foregroundStyle(isConnected ? Color.accentColor : (isOnline ? Color.green : Color.secondary))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            if isConnected && !linkBadge.isEmpty {
                Text(linkBadge)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let dev = device {
                Text(dev.formattedTarget)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let sess = session {
                Text(sess.target)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let sess = session, isConnected {
                Button(L10n.t("session.full_desktop")) {
                    sess.openFullDesktop()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button(L10n.t("btn.disconnect")) {
                    state.disconnectSession(id: sess.id)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.red)
                .padding(.horizontal, 6)
            } else if let dev = device {
                Button(L10n.t("btn.connect")) {
                    state.connectDevice(dev, autoOpenDesktop: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isConnecting)
            } else if let sess = session {
                Button(L10n.t("btn.connect")) {
                    sess.connect(password: state.quickConnectPassword, autoOpenDesktop: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isConnecting)
            }

            if let dev = device {
                Button {
                    state.openLinkDiagnostics(for: dev)
                } label: {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.t("devices.menu_diagnose"))

                Menu {
                    Button(L10n.t("devices.menu_edit")) {
                        editingDevice = dev
                    }
                    Button(L10n.t("editor.favorite_toggle")) {
                        deviceBook.toggleFavorite(id: dev.id)
                    }
                    Button(L10n.t("devices.menu_copy_addr")) {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(dev.target, forType: .string)
                        onToast(dev.formattedTarget)
                    }
                    Divider()
                    Button(L10n.t("devices.menu_delete"), role: .destructive) {
                        state.deleteManagedDevice(dev)
                        onDeleteFallback()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24)
            }
        }
    }
}

// ============================================================================
// Device Workspace Canvas (Adaptive Panes Grid + Remote Apps + Mode Picker)
// ============================================================================

private struct SoloPaneDeviceCanvas: View {
    @ObservedObject var state: AppState
    let device: ManagedRemoteDevice?
    let session: RemotePeerSession?
    var onToast: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let sess = session {
                    SoloPaneSessionLiveBody(
                        state: state,
                        device: device,
                        session: sess,
                        onToast: onToast
                    )
                } else if let dev = device {
                    SoloPaneDisconnectedDeviceBody(
                        targetDisplay: dev.formattedTarget,
                        groupDisplay: L10n.displayGroupTag(dev.groupTag),
                        notes: dev.notes,
                        onConnectApps: { state.connectDevice(dev, autoOpenDesktop: false) },
                        onConnectDesktop: { state.connectDevice(dev, autoOpenDesktop: true) }
                    )
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SoloPaneDisconnectedDeviceBody: View {
    let targetDisplay: String
    let groupDisplay: String?
    let notes: String
    var onConnectApps: () -> Void
    var onConnectDesktop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
                modeCard(
                    title: L10n.t("client.connect_pick_apps"),
                    subtitle: L10n.t("tab.remote_home.sub"),
                    icon: "macwindow.on.rectangle",
                    recommended: true,
                    action: onConnectApps
                )

                modeCard(
                    title: L10n.t("client.open_desktop"),
                    subtitle: L10n.t("client.open_desktop_help"),
                    icon: "display",
                    recommended: false,
                    action: onConnectDesktop
                )
            }

            // Minimal Metadata Table
            VStack(spacing: 0) {
                metaRow(label: L10n.t("client.target_label"), value: targetDisplay, monospaced: true)
                if let groupDisplay, !groupDisplay.isEmpty {
                    Divider()
                    metaRow(label: L10n.t("editor.group_label"), value: groupDisplay, monospaced: false)
                }
                if !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Divider()
                    metaRow(label: L10n.t("editor.notes_label"), value: notes, monospaced: false)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
        }
        .frame(maxWidth: 680, alignment: .leading)
    }

    private func modeCard(
        title: String,
        subtitle: String,
        icon: String,
        recommended: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(recommended ? Color.accentColor : Color.secondary)
                        .frame(width: 34, height: 34)
                        .background((recommended ? Color.accentColor : Color.secondary).opacity(0.11))
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Spacer()
                    if recommended {
                        Text(L10n.t("home.quick_connect"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.11))
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func metaRow(label: String, value: String, monospaced: Bool) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, design: monospaced ? .monospaced : .default))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct SoloPaneSessionLiveBody: View {
    @ObservedObject var state: AppState
    let device: ManagedRemoteDevice?
    @ObservedObject var session: RemotePeerSession
    var onToast: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if session.phase.isConnecting || session.phase.errorReason != nil {
                QuickConnectStepBanner(
                    session: session,
                    onCancel: { state.disconnectSession(id: session.id) },
                    onDismissError: { session.clearError() }
                )
            }

            if !session.phase.isConnected && !session.phase.isConnecting {
                if let dev = device {
                    SoloPaneDisconnectedDeviceBody(
                        targetDisplay: dev.formattedTarget,
                        groupDisplay: L10n.displayGroupTag(dev.groupTag),
                        notes: dev.notes,
                        onConnectApps: { state.connectDevice(dev, autoOpenDesktop: false) },
                        onConnectDesktop: { state.connectDevice(dev, autoOpenDesktop: true) }
                    )
                } else {
                    SoloPaneDisconnectedDeviceBody(
                        targetDisplay: session.target,
                        groupDisplay: nil,
                        notes: "",
                        onConnectApps: { session.connect(password: state.quickConnectPassword, autoOpenDesktop: false) },
                        onConnectDesktop: { session.connect(password: state.quickConnectPassword, autoOpenDesktop: true) }
                    )
                }
            }

            if session.phase.isConnected {
                // Section 1: Open Seamless Windows (Adaptive Grid, Zero FPS Clutter)
                if !session.openPanes.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L10n.f("session.open_windows_count", session.openPanes.count))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 185), spacing: 12)], spacing: 12) {
                            ForEach(session.openPanes) { pane in
                                openPaneCard(pane)
                            }
                        }
                    }
                }

                // Section 2: Remote Applications (Adaptive Grid, Click to Pop Out)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L10n.t("client.connect_pick_apps"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            session.refreshApps()
                        } label: {
                            Label(L10n.t("session.refresh_apps"), systemImage: "arrow.clockwise")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }

                    if session.remoteApps.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L10n.t("session.syncing_apps"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 12)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                            ForEach(session.remoteApps) { app in
                                Button {
                                    session.openApp(app)
                                    onToast(app.name)
                                } label: {
                                    HStack(spacing: 8) {
                                        if let icon = session.compositedIcons[app.bundle_id] {
                                            Image(nsImage: icon)
                                                .resizable()
                                                .frame(width: 22, height: 22)
                                        } else {
                                            Image(systemName: "app.fill")
                                                .font(.system(size: 15))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 22, height: 22)
                                        }
                                        Text(app.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // Section 3: Quiet Inline Session Controls
                Divider()

                HStack(spacing: 10) {
                    sessionTogglePill(
                        title: session.isAudioMuted ? L10n.t("session.audio_muted") : L10n.t("session.remote_audio"),
                        icon: session.isAudioMuted ? "speaker.slash" : "speaker.wave.2",
                        isOn: !session.isAudioMuted
                    ) {
                        session.isAudioMuted.toggle()
                    }

                    sessionTogglePill(
                        title: L10n.t("session.mute_host_speakers"),
                        icon: "speaker.slash.circle",
                        isOn: session.muteHostSpeakers
                    ) {
                        session.muteHostSpeakers.toggle()
                    }
                    .disabled(session.isAudioMuted)
                    .opacity(session.isAudioMuted ? 0.5 : 1)

                    sessionTogglePill(
                        title: L10n.t("settings.clipboard_sync"),
                        icon: "doc.on.clipboard",
                        isOn: state.clipboardSyncEnabled
                    ) {
                        state.clipboardSyncEnabled.toggle()
                    }

                    Spacer()
                }
            }
        }
    }

    private func openPaneCard(_ pane: OpenPaneItem) -> some View {
        Button {
            session.focusWindows(subKey: pane.id, fallbackAppName: pane.appName)
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    if let bid = pane.bundleID, let icon = session.compositedIcons[bid] {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 15, height: 15)
                    } else {
                        Circle()
                            .fill(pane.isFullDesktop ? Color.green : Color.accentColor)
                            .frame(width: 7, height: 7)
                    }
                    Text(pane.appName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button {
                        session.closeWindows(subKey: pane.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                // Miniature native window wireframe preview
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 3.5) {
                        Circle().fill(Color.primary.opacity(0.18)).frame(width: 5, height: 5)
                        Circle().fill(Color.primary.opacity(0.18)).frame(width: 5, height: 5)
                        Spacer()
                    }
                    Spacer(minLength: 8)
                    Text(pane.title)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .frame(height: 58)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                )
            }
            .padding(11)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func sessionTogglePill(title: String, icon: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(isOn ? Color.primary.opacity(0.075) : Color.clear)
            .foregroundStyle(isOn ? Color.primary : Color.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isOn ? 0.16 : 0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// ============================================================================
// This Machine (Host) Canvas
// ============================================================================

private struct SoloPaneThisMachineCanvas: View {
    @ObservedObject var state: AppState
    var onToast: (String) -> Void
    var onOpenSecurity: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Tactile Pairing Code Card
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("host.device_code_label"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text(state.myFormattedDeviceCode)
                                .font(.system(size: 28, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        Spacer()
                        HStack(spacing: 8) {
                            Button {
                                state.copyInvitationBundle()
                                onToast(state.myFormattedDeviceCode)
                            } label: {
                                Text(L10n.t("host.copy_code_pin"))
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .buttonStyle(.borderedProminent)

                            if state.isHostRunning {
                                Button {
                                    state.copyMyHostTicket()
                                    onToast(L10n.t("host.ticket_btn"))
                                } label: {
                                    Image(systemName: "link")
                                }
                                .buttonStyle(.bordered)
                                .help(L10n.t("host.ticket_help"))
                            }
                        }
                    }

                    Divider()

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t("host.pin_label"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            if state.isHostPasswordRevealed {
                                TextField(L10n.t("host.pin_placeholder"), text: $state.hostPIN)
                                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 170)
                                    .disabled(state.isHostRunning)
                            } else {
                                Text(String(repeating: "•", count: min(12, max(6, state.hostPIN.count))))
                                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                            }
                        }

                        Spacer()

                        Button {
                            state.isHostPasswordRevealed.toggle()
                        } label: {
                            Image(systemName: state.isHostPasswordRevealed ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(L10n.t("host.toggle_pin_help"))

                        if !state.isHostRunning {
                            Menu {
                                Button(L10n.t("host.pin_custom_edit")) { state.isHostPasswordRevealed = true }
                                Divider()
                                Button(L10n.t("host.pin_refresh_6")) { state.regenerateHostPIN(strong: false) }
                                Button(L10n.t("host.pin_refresh_8")) { state.regenerateHostPIN(strong: true) }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .menuStyle(.borderlessButton)
                            .frame(width: 24)
                            .help(L10n.t("host.pin_change_help"))
                        }
                    }
                }
                .padding(20)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                // Quiet Host Preferences & Permissions List
                VStack(spacing: 0) {
                    Toggle(L10n.t("settings.allow_privacy_black_screen"), isOn: $state.allowPrivacyBlackScreen)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    Divider()
                    Toggle(L10n.t("settings.lock_on_disconnect"), isOn: $state.lockScreenOnDisconnect)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    Divider()
                    HStack {
                        Text(L10n.t("tab.security_permissions"))
                            .font(.system(size: 12.5))
                        Spacer()
                        Button {
                            if !state.hasAllHostPermissions {
                                state.openPermissionGuide(startHostWhenReady: !state.isHostRunning)
                            } else {
                                onOpenSecurity()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(state.hasAllHostPermissions ? Color.green : Color.orange)
                                    .frame(width: 6.5, height: 6.5)
                                Text(state.hasAllHostPermissions ? L10n.t("status.ready") : state.missingHostPermissionSummary)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(state.hasAllHostPermissions ? Color.green : Color.orange)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                )
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(24)
        }
    }
}

// ============================================================================
// Quick Connect Modal Sheet
// ============================================================================

private struct SoloPaneQuickConnectSheet: View {
    @ObservedObject var state: AppState
    @ObservedObject var deviceBook: DeviceBookStore
    var onDismiss: () -> Void
    var onConnected: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.t("client.card_title"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                TailPeerMenu(provider: state.tailscale, choose: state.chooseTailscalePeer)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("client.target_label"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SmartTargetTextField(
                    placeholder: L10n.t("client.target_placeholder"),
                    text: $state.quickConnectTarget,
                    fontSize: 14,
                    onSubmit: {
                        state.connectFromQuickInput(autoOpenDesktop: false)
                        onConnected()
                    }
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("client.pw_label"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Group {
                        if state.isQuickPasswordRevealed {
                            TextField(L10n.t("client.pw_placeholder"), text: $state.quickConnectPassword)
                        } else {
                            SecureField(L10n.t("client.pw_placeholder"), text: $state.quickConnectPassword)
                        }
                    }
                    .font(.system(size: 13, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        state.connectFromQuickInput(autoOpenDesktop: false)
                        onConnected()
                    }

                    Button {
                        state.isQuickPasswordRevealed.toggle()
                    } label: {
                        Image(systemName: state.isQuickPasswordRevealed ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }

            HStack(spacing: 10) {
                Button(L10n.t("client.open_desktop")) {
                    state.connectFromQuickInput(autoOpenDesktop: true)
                    onConnected()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button(L10n.t("client.connect_pick_apps")) {
                    state.connectFromQuickInput(autoOpenDesktop: false)
                    onConnected()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 440)
    }
}

// ============================================================================
// Unified Preferences & Diagnostics Sheet (Houses All 4 Secondary Tools)
// ============================================================================

private struct SoloPanePreferencesSheet: View {
    @ObservedObject var state: AppState
    @ObservedObject var deviceBook: DeviceBookStore
    @State var selectedTab: PreferencesSheetTab
    var onAddDevice: () -> Void
    var onClose: () -> Void

    init(
        state: AppState,
        deviceBook: DeviceBookStore,
        initialTab: PreferencesSheetTab,
        onAddDevice: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.state = state
        self.deviceBook = deviceBook
        self._selectedTab = State(initialValue: initialTab)
        self.onAddDevice = onAddDevice
        self.onClose = onClose
    }

    var body: some View {
        HStack(spacing: 0) {
            // macOS System Settings Translucent Sidebar
            VStack(alignment: .leading, spacing: 3) {
                ForEach(PreferencesSheetTab.settingsTabs) { tab in
                    sidebarRow(tab)
                }

                Divider()
                    .padding(.vertical, 8)
                    .padding(.horizontal, 6)

                sidebarRow(.diagnostics)

                Spacer()

                Button {
                    state.copyDiagnosticLogs()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                        Text(L10n.t("btn.copy_diag_logs"))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(12)
            .frame(width: 196)
            .background(.ultraThinMaterial)

            Divider()

            VStack(spacing: 0) {
                // Single-line native header
                HStack(spacing: 10) {
                    Text(selectedTab.title)
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 22)
                .frame(height: 50)

                Divider()

                Group {
                    switch selectedTab {
                    case .general:
                        GeneralSettingsView(state: state, scope: .general)
                    case .media:
                        GeneralSettingsView(state: state, scope: .media)
                    case .synergy:
                        GeneralSettingsView(state: state, scope: .synergy)
                    case .security:
                        SecurityAndPermissionsView(state: state)
                    case .network:
                        NetworkAndLogsView(state: state)
                    case .diagnostics:
                        LinkDiagnosticsView(state: state, deviceBook: deviceBook, onAddDevice: onAddDevice)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 840, height: 580)
    }

    private func sidebarRow(_ tab: PreferencesSheetTab) -> some View {
        let isSelected = (selectedTab == tab)
        return Button {
            selectedTab = tab
        } label: {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(isSelected ? tab.badgeColor : tab.badgeColor.opacity(0.16))
                        .frame(width: 22, height: 22)
                    Image(systemName: tab.icon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.white : tab.badgeColor)
                }
                Text(tab.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.085) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
