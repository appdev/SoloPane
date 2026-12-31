import AppKit
import Combine
import SwiftUI

enum SidebarTab: String, CaseIterable, Identifiable {
    case remoteHome = "remote"
    case deviceList = "devices"
    case linkDiagnostics = "diagnostics"
    case securityPermissions = "security"
    case networkLogs = "network"
    case generalSettings = "settings"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remoteHome: return L10n.t("tab.remote_home")
        case .deviceList: return L10n.t("tab.device_list")
        case .linkDiagnostics: return L10n.t("tab.link_diagnostics")
        case .securityPermissions: return L10n.t("tab.security_permissions")
        case .networkLogs: return L10n.t("tab.network_logs")
        case .generalSettings: return L10n.t("tab.general_settings")
        }
    }

    var icon: String {
        switch self {
        case .remoteHome: return "desktopcomputer.and.arrow.down"
        case .deviceList: return "laptopcomputer.and.iphone"
        case .linkDiagnostics: return "waveform.path.ecg"
        case .securityPermissions: return "shield.lefthalf.filled"
        case .networkLogs: return "antenna.radiowaves.left.and.right"
        case .generalSettings: return "gearshape"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    // Host & Discovery bridges
    let hostBridge = OpenUUBridge()
    let probeBridge = OpenUUBridge()
    let diagBridge = OpenUUBridge()
    var updater = AppUpdater()
    var communityFeed = CommunityFeedManager()
    private var captureManager = MultiWindowCaptureManager()
    private let hostCaptureGeneration = HostCaptureGeneration()
    let inputInjector = InputInjector()
    let sleepPreventer = SleepPreventer()
    let dockProxyManager = DockProxyManager()
    let virtualDisplayManager = VirtualDisplayManager()
    lazy var mobileViewportCoordinator = MobileViewportCoordinator(virtualDisplayManager: virtualDisplayManager)
    let appLibraryCatalog = HostAppLibraryCatalog()
    private var requestedRunningAppsSession: UInt64?
    private var appIconPolicy = HostAppIconPolicy()
    private var lastSentAppList: (session: UInt64, apps: [RemoteAppSummary])?
    private var previewSubscription: UInt64?
    private var previewRefresh = DisplayPreviewRefresh()
    private var previewTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    let clipboardSync = ClipboardSyncManager()
    let notificationMonitor = NotificationBadgeMonitor()
    let clientNotificationManager = ClientNotificationManager.shared

    // Multi-Host Device Book & Concurrent Sessions
    let deviceBook = DeviceBookStore()
    let tailscale = TailscaleProvider()
    @Published var sessions: [String: RemotePeerSession] = [:]
    @Published var activeSessionOrder: [String] = []
    @Published var selectedSessionID: String?
    private var nextSessionIndex: Int = 0

    // Host incoming file-drop batching
    private var pendingDroppedFiles: [UInt32: [URL]] = [:]
    private var pendingDropTasks: [UInt32: Task<Void, Never>] = [:]
    private var clipboardOfferBridges: [String: OpenUUBridge] = [:]
    private var clipboardOfferBridgeOrder: [String] = []
    private var mirroredTaskBridges: [String: OpenUUBridge] = [:]

    private enum PrefKey {
        static let manualHostIP = "openuu.client.lastHostIP"
        static let manualHostPort = "openuu.client.lastHostPort"
        static let hostPIN = "openuu.host.savedPIN"
        static let silentClick = "openuu.host.silentClickMode"
        static let hoverCursor = "openuu.host.hoverCursorSync"
        static let preventSleep = "openuu.host.preventDisplaySleep"
        static let captureScheme = "openuu.host.captureScheme"
        static let clipboardSync = "openuu.shared.clipboardSync"
        static let notificationSync = "openuu.shared.notificationSync"
        static let dynamicRes = "openuu.host.dynamicResolutionBoost"
        static let targetFPS = "openuu.host.targetFPS"
        static let defaultQuality = "openuu.client.defaultQualityMode"
        static let singleWindowMouseMode = "openuu.client.singleWindowMouseMode"
        static let debugHUD = "openuu.client.showDebugHUD"
        static let remoteAudioSync = "openuu.host.remoteAudioSync"
        static let muteHostAudio = "openuu.host.muteHostAudio"
        static let allowPrivacyBlackScreen = "openuu.host.allowPrivacyBlackScreen"
        static let lockScreenOnDisconnect = "openuu.host.lockScreenOnDisconnect"
        static let autoUnlockEnabled = "openuu.host.autoUnlockEnabled"
        static let relockAfterAutoUnlock = "openuu.host.relockAfterAutoUnlock"
        static let privacyScreenOnAutoUnlock = "openuu.host.privacyScreenOnAutoUnlock"
        static let unlockSecretVerifiedAt = "openuu.host.unlockSecretVerifiedAt"
        static let suppressAntiFraudWarning = "openuu.host.suppressAntiFraudWarning"
        static let autoStartHostOnLaunch = "openuu.host.autoStartOnLaunch"
    }

    enum CaptureScheme: String, CaseIterable, Identifiable {
        case mainScreen = "main"
        case virtualDisplay = "virtual"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .mainScreen: return L10n.t("settings.scheme_main")
            case .virtualDisplay: return L10n.t("settings.scheme_virtual")
            }
        }
    }

    // Navigation & UI state
    @Published var selectedTab: SidebarTab = .remoteHome
    @Published var statusLog: String = L10n.t("status.ready") {
        didSet {
            if statusLog != oldValue {
                OpenUULogger.shared.debug("UI", statusLog)
            }
        }
    }
    @Published var logEntries: [OpenUULogEntry] = []
    @Published var selectedLogLevel: OpenUULogLevel = .debug

    // Host state
    @Published var isHostRunning = false
    @Published var activeStreamCount: Int = 0 {
        didSet {
            syncHostDiagState()
        }
    }
    @Published var hostPort: UInt16 = 39481
    @Published var hostPIN: String = UserDefaults.standard.string(forKey: PrefKey.hostPIN) ?? String(format: "%06d", Int.random(in: 0...999999)) {
        didSet { UserDefaults.standard.set(hostPIN, forKey: PrefKey.hostPIN) }
    }
    @Published var isHostPasswordRevealed: Bool = false
    @Published var isQuickPasswordRevealed: Bool = false
    @Published var silentClickMode: Bool = UserDefaults.standard.object(forKey: PrefKey.silentClick) as? Bool ?? false {
        didSet {
            inputInjector.silentMode = silentClickMode
            UserDefaults.standard.set(silentClickMode, forKey: PrefKey.silentClick)
        }
    }
    @Published var hoverCursorSync: Bool = UserDefaults.standard.object(forKey: PrefKey.hoverCursor) as? Bool ?? true {
        didSet {
            inputInjector.hoverCursorSync = hoverCursorSync
            UserDefaults.standard.set(hoverCursorSync, forKey: PrefKey.hoverCursor)
        }
    }
    @Published var preventDisplaySleep: Bool = UserDefaults.standard.object(forKey: PrefKey.preventSleep) as? Bool ?? true {
        didSet {
            updateHostPowerAssertions()
            UserDefaults.standard.set(preventDisplaySleep, forKey: PrefKey.preventSleep)
        }
    }
    @Published var dynamicResolutionBoost: Bool = UserDefaults.standard.object(forKey: PrefKey.dynamicRes) as? Bool ?? true {
        didSet {
            captureManager.dynamicResolutionEnabled = dynamicResolutionBoost
            UserDefaults.standard.set(dynamicResolutionBoost, forKey: PrefKey.dynamicRes)
            syncHostDiagState()
        }
    }
    @Published var targetFPS: Int = {
        let saved = UserDefaults.standard.integer(forKey: PrefKey.targetFPS)
        return [30, 45, 60].contains(saved) ? saved : 45
    }() {
        didSet {
            captureManager.targetFPS = targetFPS
            UserDefaults.standard.set(targetFPS, forKey: PrefKey.targetFPS)
            syncHostDiagState()
        }
    }
    @Published var defaultQualityMode: StreamQualityMode = {
        if let saved = UserDefaults.standard.object(forKey: PrefKey.defaultQuality) as? Int,
           let mode = StreamQualityMode(rawValue: UInt32(max(0, saved))) {
            return mode
        }
        return .auto
    }() {
        didSet {
            UserDefaults.standard.set(Int(defaultQualityMode.rawValue), forKey: PrefKey.defaultQuality)
            for sess in sessions.values {
                sess.applyStreamQuality(mode: defaultQualityMode)
            }
        }
    }
    @Published var defaultSingleWindowMouseMode: SingleWindowMouseMode = {
        if let saved = UserDefaults.standard.object(forKey: PrefKey.singleWindowMouseMode) as? Int,
           let mode = SingleWindowMouseMode(rawValue: UInt32(max(0, saved))) {
            return mode
        }
        return .full
    }() {
        didSet {
            UserDefaults.standard.set(Int(defaultSingleWindowMouseMode.rawValue), forKey: PrefKey.singleWindowMouseMode)
            for sess in sessions.values where sess.singleWindowMouseMode != defaultSingleWindowMouseMode {
                sess.applySingleWindowMouseMode(defaultSingleWindowMouseMode, notifyOwner: false)
            }
        }
    }
    @Published var showDebugHUD: Bool = UserDefaults.standard.object(forKey: PrefKey.debugHUD) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(showDebugHUD, forKey: PrefKey.debugHUD)
            for sess in sessions.values {
                sess.showDebugHUD = showDebugHUD
        sess.qualityMode = defaultQualityMode
            }
        }
    }
    @Published var clipboardSyncEnabled: Bool = UserDefaults.standard.object(forKey: PrefKey.clipboardSync) as? Bool ?? true {
        didSet {
            clipboardSync.isEnabled = clipboardSyncEnabled
            UserDefaults.standard.set(clipboardSyncEnabled, forKey: PrefKey.clipboardSync)
        }
    }
    @Published var notificationSyncEnabled: Bool = UserDefaults.standard.object(forKey: PrefKey.notificationSync) as? Bool ?? true {
        didSet {
            notificationMonitor.setEnabled(notificationSyncEnabled)
            clientNotificationManager.isEnabled = notificationSyncEnabled
            UserDefaults.standard.set(notificationSyncEnabled, forKey: PrefKey.notificationSync)
        }
    }
    @Published var remoteAudioEnabled: Bool = UserDefaults.standard.object(forKey: PrefKey.remoteAudioSync) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(remoteAudioEnabled, forKey: PrefKey.remoteAudioSync)
            syncHostAudioPreferences()
        }
    }
    @Published var muteHostAudioDuringRemote: Bool = UserDefaults.standard.object(forKey: PrefKey.muteHostAudio) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(muteHostAudioDuringRemote, forKey: PrefKey.muteHostAudio)
            clientRequestedMuteHost = nil
            syncHostAudioPreferences()
        }
    }
    @Published var allowPrivacyBlackScreen: Bool = UserDefaults.standard.object(forKey: PrefKey.allowPrivacyBlackScreen) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(allowPrivacyBlackScreen, forKey: PrefKey.allowPrivacyBlackScreen)
            if allowPrivacyBlackScreen {
                if hasActiveHostClient {
                    PrivacyScreenManager.shared.setSessionHotkeyArmed(true)
                    PrivacyScreenManager.shared.enable(reason: "host_setting_enabled")
                }
            } else {
                PrivacyScreenManager.shared.disable(reason: "host_setting_disabled", keepHotkeyArmed: false)
            }
            if hasActiveHostClient {
                pushHostScreenPowerStateToClient(hint: allowPrivacyBlackScreen ? "ok" : "disabled_on_host")
            }
        }
    }
    @Published var isPrivacyBlackScreenActive: Bool = false
    /// 由核心库保存在设备身份文件里，这里只跟随快照刷新。
    @Published private(set) var lanDiscoverable: Bool = true
    @Published var lockScreenOnDisconnect: Bool = UserDefaults.standard.object(forKey: PrefKey.lockScreenOnDisconnect) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(lockScreenOnDisconnect, forKey: PrefKey.lockScreenOnDisconnect)
        }
    }
    @Published var autoUnlockEnabled: Bool = UserDefaults.standard.object(forKey: PrefKey.autoUnlockEnabled) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(autoUnlockEnabled, forKey: PrefKey.autoUnlockEnabled)
            if autoUnlockEnabled {
                autoUnlockCoordinator.resetFailureCounter()
            }
            if hasActiveHostClient {
                pushHostLockStateToClient()
            }
        }
    }
    @Published var relockAfterAutoUnlock: Bool = UserDefaults.standard.object(forKey: PrefKey.relockAfterAutoUnlock) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(relockAfterAutoUnlock, forKey: PrefKey.relockAfterAutoUnlock)
        }
    }
    @Published var privacyScreenOnAutoUnlock: Bool = UserDefaults.standard.object(forKey: PrefKey.privacyScreenOnAutoUnlock) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(privacyScreenOnAutoUnlock, forKey: PrefKey.privacyScreenOnAutoUnlock)
        }
    }
    @Published var unlockSecretVerifiedAt: String = UserDefaults.standard.string(forKey: PrefKey.unlockSecretVerifiedAt) ?? "" {
        didSet {
            UserDefaults.standard.set(unlockSecretVerifiedAt, forKey: PrefKey.unlockSecretVerifiedAt)
        }
    }
    let screenLockMonitor = ScreenLockMonitor()
    let autoUnlockCoordinator = AutoUnlockCoordinator()
    private var unlockedByOpenUU: Bool = false
    private lazy var idleRelock = IdleRelockTimer { [weak self] in self?.relockIdleHost() }
    private var pendingStartSessions: [(bundleID: String, windowID: UInt32)] = []
    private var autoUnlockFailureHint: String?
    private var isRecheckingAccessibilityForUnlock: Bool = false
    private var clientRequestedAudioEnabled: Bool = true
    private var clientRequestedMuteHost: Bool? = nil
    @Published var captureScheme: CaptureScheme = CaptureScheme(rawValue: UserDefaults.standard.string(forKey: PrefKey.captureScheme) ?? "main") ?? .mainScreen {
        didSet {
            UserDefaults.standard.set(captureScheme.rawValue, forKey: PrefKey.captureScheme)
            applyCaptureScheme()
        }
    }
    @Published var hasActiveHostClient: Bool = false
    @Published var isHostSessionPhysicalLan: Bool = false
    @Published var isVirtualDisplayFallbackForWan: Bool = false

    /// Mode C (Virtual Display Isolation) is strictly permitted ONLY during an active,
    /// Host-verified direct physical LAN session (v0.10.5 security policy).
    var effectiveUseVirtualDisplay: Bool {
        isHostRunning && hasActiveHostClient && isHostSessionPhysicalLan && captureScheme == .virtualDisplay
    }
    @Published var hasAccessibilityPermission: Bool = InputInjector.hasAccessibilityPermission(prompt: false)
    @Published var hasScreenRecordingPermission: Bool = CGPreflightScreenCaptureAccess()
    @Published var hasDirectCapturePermission: Bool = false
    @Published var showingAntiFraudSheet: Bool = false
    @Published var suppressAntiFraudWarning: Bool = UserDefaults.standard.bool(forKey: PrefKey.suppressAntiFraudWarning) {
        didSet {
            UserDefaults.standard.set(suppressAntiFraudWarning, forKey: PrefKey.suppressAntiFraudWarning)
        }
    }
    @Published var launchAtLogin: Bool = false
    @Published var launchAtLoginRequiresApproval: Bool = false
    @Published var autoStartHostOnLaunch: Bool = UserDefaults.standard.bool(forKey: PrefKey.autoStartHostOnLaunch) {
        didSet {
            UserDefaults.standard.set(autoStartHostOnLaunch, forKey: PrefKey.autoStartHostOnLaunch)
        }
    }
    @Published private(set) var showMenuBarIcon: Bool = BackgroundPresencePreferences.load().showMenuBarIcon
    @Published private(set) var hideDockInBackground: Bool = BackgroundPresencePreferences.load().hideDockInBackground

    var backgroundPresencePrefs: BackgroundPresencePreferences {
        BackgroundPresencePreferences(
            showMenuBarIcon: showMenuBarIcon,
            hideDockInBackground: hideDockInBackground
        )
    }

    func setShowMenuBarIcon(_ enabled: Bool) {
        let updated = backgroundPresencePrefs.settingShowMenuBarIcon(enabled)
        applyBackgroundPresencePreferences(updated)
    }

    func setHideDockInBackground(_ enabled: Bool) {
        let updated = backgroundPresencePrefs.settingHideDockInBackground(enabled)
        applyBackgroundPresencePreferences(updated)
    }

    private func applyBackgroundPresencePreferences(_ updated: BackgroundPresencePreferences) {
        let changed = (updated.showMenuBarIcon != showMenuBarIcon) || (updated.hideDockInBackground != hideDockInBackground)
        updated.save()
        if showMenuBarIcon != updated.showMenuBarIcon {
            showMenuBarIcon = updated.showMenuBarIcon
        }
        if hideDockInBackground != updated.hideDockInBackground {
            hideDockInBackground = updated.hideDockInBackground
        }
        if changed {
            MenuBarAndDockCoordinator.shared.syncStatusItemAndActivationPolicy()
        }
    }
    @Published var showingPermissionGuideSheet: Bool = false
    @Published var pendingStartHostAfterPermission: Bool = false
    @Published var permissionCheckFeedback: String = ""
    private var antiFraudConfirmedForCurrentAttempt: Bool = false

    // Link Diagnostics ("链路检测") State
    @Published var diagSelectedDeviceID: String?
    @Published var diagPasswordInput: String = ""
    @Published var diagRememberPassword: Bool = true
    @Published var diagNeedsPasswordPrompt: Bool = false
    /// True while any probe is in flight (it may belong to a device other than the selected one).
    @Published var diagIsRunning: Bool = false
    /// Device whose probe is currently in flight; stage/progress below belong to this device.
    @Published var diagTestingDeviceID: String?
    @Published var diagStageKey: String = ""
    @Published var diagProgressValue: Double = 0.0
    /// Per-device in-memory report cache. Survives tab switches, window close/reopen and device re-selection.
    @Published var diagReportsByDeviceID: [String: LinkDiagReportModel] = [:]
    @Published var diagTelemetryByDeviceID: [String: VideoStreamTelemetry] = [:]
    @Published var diagCheckedAtByDeviceID: [String: Date] = [:]
    @Published var diagOptimizationFeedback: String = ""
    private var activeDiagSessionID: String?
    /// Bumped on every start/cancel so callbacks from superseded probes are ignored.
    private var diagRunToken: Int = 0

    var diagReport: LinkDiagReportModel? {
        guard let id = diagSelectedDeviceID else { return nil }
        return diagReportsByDeviceID[id]
    }

    var diagLiveTelemetrySnapshot: VideoStreamTelemetry? {
        guard let id = diagSelectedDeviceID else { return nil }
        return diagTelemetryByDeviceID[id]
    }

    var diagLastCheckedAt: Date? {
        guard let id = diagSelectedDeviceID else { return nil }
        return diagCheckedAtByDeviceID[id]
    }

    /// True only when the in-flight probe targets the device currently shown in the Link Check pane.
    var diagIsRunningForSelected: Bool {
        diagIsRunning && diagTestingDeviceID != nil && diagTestingDeviceID == diagSelectedDeviceID
    }

    var hasEffectiveScreenRecordingPermission: Bool {
        hasScreenRecordingPermission || hasDirectCapturePermission
    }

    var hasAllHostPermissions: Bool {
        hasEffectiveScreenRecordingPermission && hasAccessibilityPermission
    }

    var missingHostPermissionSummary: String {
        switch (hasEffectiveScreenRecordingPermission, hasAccessibilityPermission) {
        case (true, true): return ""
        case (false, false): return L10n.t("perm.missing_both")
        case (false, true): return L10n.t("perm.missing_screen")
        case (true, false): return L10n.t("perm.missing_ax")
        }
    }

    // Quick-connect fields on Home tab
    @Published var discoveredPeers: [DiscoveredPeer] = []
    @Published var quickConnectTarget: String = DeviceCodeFormatter.formatInput(
        UserDefaults.standard.string(forKey: PrefKey.manualHostIP) ?? ""
    ) {
        didSet {
            UserDefaults.standard.set(
                DeviceCodeFormatter.sanitizeForUse(quickConnectTarget),
                forKey: PrefKey.manualHostIP
            )
            guard quickConnectTarget != oldValue else { return }
            quickPassword.targetChanged(savedPassword: savedQuickPassword)
        }
    }
    @Published var quickConnectPort: String = UserDefaults.standard.string(forKey: PrefKey.manualHostPort) ?? "39481" {
        didSet { UserDefaults.standard.set(quickConnectPort, forKey: PrefKey.manualHostPort) }
    }
    @Published private var quickPassword = QuickPassword()
    var quickConnectPassword: String {
        get { quickPassword.value }
        set { quickPassword.type(newValue) }
    }
    private var savedQuickPassword: String? {
        deviceBook.findMatchingDevice(forTarget: quickConnectTarget)?.savedPassword
    }

    /// Fills the quick connect fields. Without a target the last one is kept.
    func prepareQuickConnect(target: String? = nil, savedPassword: String? = nil) {
        if let target { quickConnectTarget = target }
        quickPassword.reset(savedPassword: savedPassword ?? savedQuickPassword)
    }

    // Identity & WAN Config state
    @Published var myFormattedDeviceCode: String = "--- --- ---"
    @Published var myRawDeviceCode: String = ""
    @Published var myHostTicket: String = ""
    @Published var coordStatusText: String = L10n.t("host.not_listening")
    private var rawCoordStatus: String = ""
    @Published var trustedPeers: [TrustedPeerModel] = []
    static let defaultRelayToken = "openuu-public-relay-fair-use"

    @Published var wanCoordURL: String = "https://openuu.1kb.ren"
    @Published var wanRelayURL: String = "https://openuu-relay.1kb.ren"
    @Published var wanRelayAuthToken: String = AppState.defaultRelayToken
    @Published var wanEnablePublicFallback: Bool = true
    @Published var wanAllowInsecureTLS: Bool = false
    @Published private(set) var wanAllowDirectInterface = true
    @Published private(set) var wanAllowCrossSubnetLan = false
    @Published private(set) var hostLink: SessionLink?

    private var discoveryTimer: Timer?
    private var presenceTickCounter: Int = 0
    private var didStartBackgroundServices = false
    private var hasOpenUserWindows = false
    private var updaterCancellables: Set<AnyCancellable> = []

    var connectedSessions: [RemotePeerSession] {
        activeSessionOrder.compactMap { id in
            guard let s = sessions[id], s.phase.isConnected || s.phase.isConnecting else { return nil }
            return s
        }
    }

    /// Active connecting or errored session to highlight inline on the Home Quick-Connect card.
    var quickStatusSession: RemotePeerSession? {
        if let selID = selectedSessionID,
           let sel = sessions[selID],
           (sel.phase.isConnecting || sel.phase.errorReason != nil) {
            return sel
        }
        return activeSessionOrder.compactMap { sessions[$0] }.first {
            $0.phase.isConnecting || $0.phase.errorReason != nil
        }
    }

    var connectedHostCount: Int {
        sessions.values.filter { $0.phase.isConnected }.count
    }

    var onlineDeviceCount: Int {
        deviceBook.devices.reduce(0) { acc, dev in
            let isOnline = (deviceBook.presenceByID[dev.id]?.isOnline == true)
                || (sessions[dev.id]?.phase.isConnected == true)
            return acc + (isOnline ? 1 : 0)
        }
    }

    var totalOpenRemoteWindows: Int {
        sessions.values.reduce(0) { $0 + $1.openWindowCount }
    }

    init() {
        UserDefaults.standard.set(hostPIN, forKey: PrefKey.hostPIN)
        // Older versions kept the last typed password here.
        UserDefaults.standard.removeObject(forKey: "openuu.client.lastPIN")
        prepareQuickConnect()

        OpenUULogger.shared.onEntryAppended = { [weak self] entry in
            guard let self, self.hasOpenUserWindows else { return }
            self.logEntries.append(entry)
            if self.logEntries.count > 400 {
                self.logEntries.removeFirst(self.logEntries.count - 400)
            }
        }
        OpenUULogger.shared.info("APP", "launched version=\(AppVersion.display) multiHost=true scheme=\(captureScheme.rawValue) fps=\(targetFPS)")

        updater.onLog = { [weak self] msg in
            self?.statusLog = msg
        }
        updater.onPrepareForRelaunch = { [weak self] in
            self?.prepareForImmediateExit()
        }
        updater.shouldSuppressAutomaticPopup = {
            !MenuBarAndDockCoordinator.hasOpenUserWindows()
        }
        updater.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &updaterCancellables)

        communityFeed.coordURLProvider = { [weak self] in
            self?.wanCoordURL ?? "https://openuu.1kb.ren"
        }
        communityFeed.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &updaterCancellables)

        AppLanguageManager.shared.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &updaterCancellables)

        refreshLaunchAtLoginStatus()

        NotificationCenter.default.addObserver(
            forName: .openuuLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLocalizedState()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.prepareForImmediateExit()
                self.tailscale.shutdown()
                await self.mobileViewportCoordinator.restoreAll(destroyMobileVirtualDisplay: true)
                self.virtualDisplayManager.destroyVirtualDisplay()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                OpenUULogger.shared.info("POWER", "screensDidSleep activeHostClient=\(self.hasActiveHostClient)")
                self.captureManager.handleDisplayDidSleep()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                OpenUULogger.shared.info("POWER", "screensDidWake activeHostClient=\(self.hasActiveHostClient)")
                self.updateHostPowerAssertions()
                if self.isHostRunning && self.hasActiveHostClient {
                    await self.captureManager.handleDisplayDidWake()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshPermission()
                if self.showingPermissionGuideSheet {
                    await self.pollPermissionsInGuideSheet(checkScreenCaptureKit: true)
                }
            }
        }

        probeBridge.onProbeResults = { [weak self] results in
            Task { @MainActor [weak self] in
                self?.deviceBook.applyProbeResults(results)
            }
        }

        tailscale.start(endpoint: hostBridge.getIdentitySnapshot()?.endpoint_id ?? "") { json in
            OpenUUBridge.setTailscaleRoutes(json)
        }
        deviceBook.isInUse = { [weak self] id in
            guard let phase = self?.sessions[id]?.phase else { return false }
            return phase.isConnected || phase.isConnecting
        }
        deviceBook.onMerged = { [weak self] removed, kept in
            self?.handleMergedDevices(removed: removed, kept: kept)
        }
        setupHostCallbacks()
        setupSharedManagers()
    }

    private func updateHostPowerAssertions() {
        sleepPreventer.updateState(
            hostListening: isHostRunning,
            activeClientConnected: isHostRunning && hasActiveHostClient,
            preventDisplaySleepDuringSession: preventDisplaySleep
        )
    }

    func reconcileClipboardSyncState() {
        let shouldRun = (isHostRunning && hasActiveHostClient) || connectedHostCount > 0
        if shouldRun {
            clipboardSync.start()
        } else {
            clipboardSync.stop()
        }
    }

    private func syncHostAudioPreferences() {
        let effectiveEnabled = remoteAudioEnabled && clientRequestedAudioEnabled
        let effectiveMuteHost = clientRequestedMuteHost ?? muteHostAudioDuringRemote
        captureManager.setAudioPreferences(enabled: effectiveEnabled, muteHost: effectiveMuteHost)
    }

    private func configurePrivacyScreenCallbacks() {
        let manager = PrivacyScreenManager.shared
        manager.excludedDisplayIDProvider = { [weak self] in
            guard let self, self.effectiveUseVirtualDisplay else { return nil }
            return self.virtualDisplayManager.displayID
        }
        manager.canReenterOnLocalHotkey = { [weak self] in
            guard let self else { return false }
            return self.hasActiveHostClient && self.allowPrivacyBlackScreen
        }
        manager.onOverlayWindowsChanged = { [weak self] _ in
            self?.captureManager.refreshDesktopPrivacyFilter()
        }
        manager.onStateChanged = { [weak self] active, reason in
            guard let self else { return }
            self.isPrivacyBlackScreenActive = active
            if self.hasActiveHostClient {
                let hint = reason == "local_exit" ? "local_exit" : "ok"
                self.pushHostScreenPowerStateToClient(hint: hint)
            }
        }
    }

    private func pushHostScreenPowerStateToClient(hint: String = "ok") {
        let effectiveHint: String
        if !hint.isEmpty && hint != "ok" {
            effectiveHint = hint
        } else if !allowPrivacyBlackScreen {
            effectiveHint = "disabled_on_host"
        } else {
            effectiveHint = "ok"
        }
        hostBridge.sendHostScreenPowerState(
            supported: true,
            allowedByHost: allowPrivacyBlackScreen,
            physicalLan: true,
            screenOffActive: PrivacyScreenManager.shared.isActive,
            statusHint: effectiveHint
        )
    }

    func pushHostLockStateToClient(phaseOverride: UInt32? = nil, hintOverride: String? = nil) {
        guard hasActiveHostClient else { return }
        let locked = screenLockMonitor.refreshNow()
        let peerTrusted = hostBridge.getHostActivePeerTrusted() == 1
        let (avail, hint) = autoUnlockCoordinator.evaluateEligibility(
            enabledOnHost: autoUnlockEnabled,
            peerAllowed: hostBridge.isHostActivePeerAutoUnlockAllowed(),
            peerTrusted: peerTrusted
        )
        if !locked || phaseOverride == 1 { autoUnlockFailureHint = nil }
        let lockedPhase: UInt32 = autoUnlockCoordinator.isUnlocking ? 3 : (autoUnlockFailureHint == nil ? 2 : 4)
        let phase: UInt32 = locked ? (phaseOverride ?? lockedPhase) : 1
        let effectiveHint = phase == 1 || phase == 3 ? "ok" : (hintOverride ?? autoUnlockFailureHint ?? hint)
        hostBridge.sendHostLockState(phase: phase, autoUnlockAvailable: avail, statusHint: effectiveHint)
        if previewRefresh.didSendLockState(unlocked: phase == 1) {
            // 等锁屏淡出动画结束再截，免得把锁屏画面留在预览里
            captureDisplayPreviews(session: hostCaptureGeneration.current, after: locked ? .zero : .seconds(1))
        }
    }

    private func executeStartSessionNow(
        bundleID: String,
        windowID: UInt32,
        session: UInt64
    ) {
        self.captureManager.discardResumeTargets()
        self.captureManager.isRelocationPaused = false
        if self.effectiveUseVirtualDisplay {
            self.inputInjector.setVirtualDisplayID(self.virtualDisplayManager.displayID)
        }
        Task { @MainActor in
            guard self.hostCaptureGeneration.current == session else { return }
            if windowID != 0 {
                await self.captureManager.focusAndShareSpecificWindow(bundleID: bundleID, windowID: windowID)
            } else {
                await self.captureManager.addSharedApp(bundleID: bundleID)
            }
            if !bundleID.isEmpty, self.appIconPolicy.useCompactIcons(on: self.hostLink?.tier) {
                await self.pushHostAppListToClient(session: session, priorityIcon: bundleID)
            }
        }
    }

    private func flushPendingStartSessions(session: UInt64) {
        guard !pendingStartSessions.isEmpty else { return }
        let queued = pendingStartSessions
        pendingStartSessions.removeAll()
        for item in queued {
            executeStartSessionNow(
                bundleID: item.bundleID,
                windowID: item.windowID,
                session: session
            )
        }
    }

    private func handleStartSessionWithUnlockGate(
        bundleID: String,
        windowID: UInt32,
        session: UInt64
    ) {
        let locked = screenLockMonitor.refreshNow()
        if activeStreamCount == 0 { idleRelock.waitForWindow() }
        executeStartSessionNow(bundleID: bundleID, windowID: windowID, session: session)
        guard locked else { return }
        // A locked host may not expose the requested app until the user unlocks it.
        if bundleID == MultiWindowCaptureManager.fullDesktopBundleID {
            // The main desktop window can switch displays, so only its latest request counts.
            let isExtra = MultiWindowCaptureManager.extraDesktopIndex(of: windowID) != nil
            pendingStartSessions.removeAll {
                $0.bundleID == bundleID && !isExtra && MultiWindowCaptureManager.extraDesktopIndex(of: $0.windowID) == nil
            }
        }
        if !pendingStartSessions.contains(where: { $0.bundleID == bundleID && $0.windowID == windowID }) {
            pendingStartSessions.append((bundleID, windowID))
        }
        guard autoUnlockFailureHint == nil, !autoUnlockCoordinator.isUnlocking else { return }
        triggerOnHostAutoUnlock(fromStartSession: true, session: session)
    }

    private func triggerOnHostAutoUnlock(
        fromStartSession: Bool,
        session: UInt64,
        allowAccessibilityRecheck: Bool = true
    ) {
        guard hasActiveHostClient, !fromStartSession || autoUnlockFailureHint == nil else { return }
        let triggerSource = fromStartSession ? "start_session" : "host_unlock_req"
        let lockedNow = screenLockMonitor.refreshNow()
        let peerTrusted = hostBridge.getHostActivePeerTrusted() == 1
        OpenUULogger.shared.info(
            "UNLOCK",
            "begin source=\(triggerSource) trusted=\(peerTrusted) locked=\(lockedNow)"
        )
        if !lockedNow {
            pushHostLockStateToClient(phaseOverride: 1, hintOverride: "ok")
            flushPendingStartSessions(session: session)
            return
        }
        let (avail, hint) = autoUnlockCoordinator.evaluateEligibility(
            enabledOnHost: autoUnlockEnabled,
            peerAllowed: hostBridge.isHostActivePeerAutoUnlockAllowed(),
            peerTrusted: peerTrusted
        )
        if !avail && hint == "needs_accessibility" && allowAccessibilityRecheck {
            if isRecheckingAccessibilityForUnlock {
                return
            }
            isRecheckingAccessibilityForUnlock = true
            // Re-check live post-event access once before refusing (recovers from stale cache
            // if a previous check timed out on wake or the user granted permission outside the guide).
            Task { @MainActor in
                let granted = await self.autoUnlockCoordinator.pollHelperAccessibility()
                self.isRecheckingAccessibilityForUnlock = false
                guard self.hostCaptureGeneration.current == session, self.hasActiveHostClient else {
                    return
                }
                OpenUULogger.shared.info("UNLOCK", "recheck_accessibility source=\(triggerSource) granted=\(granted)")
                if granted {
                    self.triggerOnHostAutoUnlock(
                        fromStartSession: fromStartSession,
                        session: session,
                        allowAccessibilityRecheck: false
                    )
                } else {
                    self.pushHostLockStateToClient(phaseOverride: 2, hintOverride: "needs_accessibility")
                }
            }
            return
        }
        if !avail {
            OpenUULogger.shared.info("UNLOCK", "ineligible source=\(triggerSource) hint=\(hint)")
            pushHostLockStateToClient(phaseOverride: 2, hintOverride: hint)
            return
        }
        let (reserved, reserveHint) = autoUnlockCoordinator.tryBeginUnlock()
        if !reserved {
            OpenUULogger.shared.info("UNLOCK", "not_reserved source=\(triggerSource) hint=\(reserveHint)")
            pushHostLockStateToClient(phaseOverride: 2, hintOverride: reserveHint)
            return
        }
        pushHostLockStateToClient(phaseOverride: 3, hintOverride: "ok")
        Task { @MainActor in
            let outcome = await self.autoUnlockCoordinator.executeReservedUnlock {
                self.autoUnlockEnabled = false
            }
            OpenUULogger.shared.info(
                "UNLOCK",
                "helper_returned code=\(outcome.helperExitCode) elapsed_ms=\(outcome.elapsedMs)"
            )
            guard self.hostCaptureGeneration.current == session, self.hasActiveHostClient else {
                let willRelock = outcome.succeeded && !self.hasActiveHostClient
                    && (self.lockScreenOnDisconnect || (outcome.unlockedByOpenUU && self.relockAfterAutoUnlock))
                OpenUULogger.shared.info(
                    "UNLOCK",
                    "final_stale hint=\(outcome.statusHint) unlocked_by_openuu=\(outcome.unlockedByOpenUU) pushed=false relock=\(willRelock)"
                )
                if willRelock {
                    SleepPreventer.lockScreen()
                } else if outcome.succeeded && outcome.unlockedByOpenUU && self.hasActiveHostClient {
                    self.unlockedByOpenUU = true
                    if self.activeStreamCount == 0 { self.idleRelock.waitForWindow() }
                }
                return
            }
            if outcome.succeeded {
                if outcome.unlockedByOpenUU {
                    self.unlockedByOpenUU = true
                    if self.activeStreamCount == 0 { self.idleRelock.waitForWindow() }
                    if self.privacyScreenOnAutoUnlock {
                        PrivacyScreenManager.shared.setSessionHotkeyArmed(true)
                        PrivacyScreenManager.shared.enable(reason: "auto_unlock_privacy")
                        self.pushHostScreenPowerStateToClient(hint: "ok")
                    }
                }
                self.pushHostLockStateToClient(phaseOverride: 1, hintOverride: "ok")
                OpenUULogger.shared.info(
                    "UNLOCK",
                    "final ok=true hint=\(outcome.statusHint) unlocked_by_openuu=\(outcome.unlockedByOpenUU) pushed=true"
                )
                self.flushPendingStartSessions(session: session)
                // Re-push lock state once after 1.5s so if the initial `UNLOCKED` message was
                // queued behind a stalling relay control stream during WebRTC P2P upgrade, the
                // fresh direct control channel delivers `UNLOCKED` immediately.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard let self, self.hostCaptureGeneration.current == session, self.hasActiveHostClient else { return }
                    self.pushHostLockStateToClient()
                }
            } else if self.screenLockMonitor.refreshNow() {
                self.autoUnlockFailureHint = outcome.statusHint
                self.pushHostLockStateToClient(phaseOverride: 4, hintOverride: outcome.statusHint)
                OpenUULogger.shared.info(
                    "UNLOCK",
                    "final ok=false hint=\(outcome.statusHint) unlocked_by_openuu=false pushed=true"
                )
            } else {
                self.flushPendingStartSessions(session: session)
            }
        }
    }

    nonisolated static func shouldRelockOnHostEnd(
        active: Bool, lockOnDisconnect: Bool, unlockedByOpenUU: Bool, relockAfterAutoUnlock: Bool
    ) -> Bool {
        active && (lockOnDisconnect || (unlockedByOpenUU && relockAfterAutoUnlock))
    }

    /// 控制端关掉了所有画面但没断开连接，把自动解锁的屏幕锁回去。
    /// 本来就没锁的电脑不管，免得关个窗口就把用户挡在外面。
    private func relockIdleHost() {
        guard hasActiveHostClient, activeStreamCount == 0, !autoUnlockCoordinator.isUnlocking,
              unlockedByOpenUU, relockAfterAutoUnlock else { return }
        OpenUULogger.shared.info("POWER", "no remote window left, relocking auto-unlocked screen")
        SleepPreventer.lockScreen()
    }

    private func endHostSession(reason: String) {
        idleRelock.cancel()
        let relock = Self.shouldRelockOnHostEnd(
            active: hasActiveHostClient, lockOnDisconnect: lockScreenOnDisconnect,
            unlockedByOpenUU: unlockedByOpenUU, relockAfterAutoUnlock: relockAfterAutoUnlock
        )
        OpenUULogger.shared.info("POWER", "host_session_end reason=\(reason) active=\(hasActiveHostClient) relock=\(relock)")
        hasActiveHostClient = false
        unlockedByOpenUU = false
        autoUnlockFailureHint = nil
        pendingStartSessions.removeAll()
        if relock {
            SleepPreventer.lockScreen()
        }
        PrivacyScreenManager.shared.disable(reason: reason)
    }

    private func setupHostCallbacks() {
        configurePrivacyScreenCallbacks()
        let generation = hostCaptureGeneration
        hostBridge.onStatus = { [weak self] msg in
            let connected = msg.hasPrefix("client connected:")
            let disconnected = msg == "client disconnected"
            let session = (connected || disconnected) ? generation.advance() : generation.current
            // Use FIFO DispatchQueue.main.async so synchronous state resets on `client connected:`
            // always execute strictly before subsequent `stream_quality` / `start_session` control events.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, generation.current == session else { return }
                    self.statusLog = L10n.f("log.host_prefix", L10n.translateCoreMessage(msg))
                    if connected || disconnected {
                        self.previewSubscription = nil
                        self.previewRefresh = DisplayPreviewRefresh()
                        self.cancelDisplayPreviews()
                    }
                    if connected {
                        // A killed client may reconnect before the old QUIC connection times out.
                        // Keep the user's apps and viewport grace, but wait for fresh stream requests.
                        self.captureManager = MultiWindowCaptureManager(replacing: self.captureManager)
                        self.configureCaptureManager(session: session)
                        self.appLibraryCatalog.stopWatching()
                        self.activeStreamCount = 0
                        self.hasActiveHostClient = true
                        self.isHostSessionPhysicalLan = false
                        self.hostLink = nil
                        self.sleepPreventer.wakeDisplay(force: true)
                        self.updateHostPowerAssertions()
                        self.reconcileEffectiveCaptureScheme(reason: "client_connected")
                        self.mobileViewportCoordinator.cancelDisconnectGrace()
                        self.clientRequestedAudioEnabled = true
                        self.clientRequestedMuteHost = nil
                        self.syncHostAudioPreferences()
                        if self.allowPrivacyBlackScreen {
                            PrivacyScreenManager.shared.setSessionHotkeyArmed(true)
                            PrivacyScreenManager.shared.enable(reason: "auto_on_connect")
                        } else {
                            PrivacyScreenManager.shared.disable(reason: "new_client_connected", keepHotkeyArmed: false)
                        }
                        self.pushHostScreenPowerStateToClient(hint: "ok")
                        // Do NOT clear unlockedByOpenUU on connect: if peer B replaces peer A without
                        // a disconnect event, peer B disconnecting must still relock the screen A unlocked.
                        self.pendingStartSessions.removeAll()
                        self.idleRelock.waitForWindow()
                        self.screenLockMonitor.onLockStateChanged = { [weak self] isLocked in
                            guard let self else { return }
                            if isLocked {
                                self.cancelDisplayPreviews()
                                self.unlockedByOpenUU = false
                            } else {
                                self.autoUnlockFailureHint = nil
                            }
                            guard self.hasActiveHostClient, generation.current == session else { return }
                            self.pushHostLockStateToClient()
                            if !isLocked && !self.screenLockMonitor.isScreenLocked {
                                // The auto-unlock completion must arm privacy before replaying requests.
                                if !self.autoUnlockCoordinator.isUnlocking {
                                    self.flushPendingStartSessions(session: session)
                                }
                                Task { @MainActor in
                                    await self.pushHostAppListToClient(session: session)
                                }
                            }
                        }
                        self.autoUnlockCoordinator.onHelperStateUpdated = { [weak self] in
                            self?.pushHostLockStateToClient()
                        }
                        self.pushHostLockStateToClient()
                        if self.autoUnlockCoordinator.helperState == .enabled && !self.autoUnlockCoordinator.hasPostEventAccess {
                            Task { @MainActor in
                                _ = await self.autoUnlockCoordinator.pollHelperAccessibility()
                                guard generation.current == session, self.hasActiveHostClient else { return }
                                self.pushHostLockStateToClient()
                            }
                        }
                        self.refreshIdentitySnapshot()
                        self.reconcileClipboardSyncState()
                        self.notificationMonitor.start()
                        Task { @MainActor in
                            _ = await self.sleepPreventer.ensureDisplayAwake()
                            guard generation.current == session else { return }
                            await self.pushHostAppListToClient(session: session, unsolicited: true)
                        }
                    } else if disconnected {
                        self.endHostSession(reason: "client_disconnected")
                        self.isHostSessionPhysicalLan = false
                        self.isVirtualDisplayFallbackForWan = false
                        self.updateHostPowerAssertions()
                        self.reconcileEffectiveCaptureScheme(reason: "disconnected")
                        self.clientRequestedAudioEnabled = true
                        self.clientRequestedMuteHost = nil
                        self.hostLink = nil
                        self.notificationMonitor.stop()
                        self.inputInjector.setRemoteMouseModeOverride(nil)
                        self.inputInjector.clearInFlightClipboardFileTransfers()
                        self.notifyClipboardPeerDisconnected(bridge: self.hostBridge)
                        self.reconcileClipboardSyncState()
                        self.stopAllHostStreams()
                    }
                }
            }
        }

        hostBridge.onControlEvent = { [weak self] evt in
            guard let self else { return }
            let session = generation.current
            switch evt.type {
            case "link_quality":
                let modeRaw = evt.link_mode ?? "lan"
                let rtt = evt.rtt_ms ?? 0
                let physLan = evt.physical_lan ?? false
                let tier = StreamNetworkTier(rawValue: modeRaw) ?? .lan
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard generation.current == session else { return }
                        self.hasActiveHostClient = true
                        self.isHostSessionPhysicalLan = physLan
                        self.updateHostPowerAssertions()
                        self.captureManager.setLink(tier, rttMs: rtt)
                        let newLink = SessionLink(tier: tier, transport: evt.link_transport, rtt: rtt)
                        let linkSwitched = self.hostLink?.tier != newLink.tier || self.hostLink?.transport != newLink.transport
                        self.hostLink = newLink
                        self.reconcileEffectiveCaptureScheme(reason: "link_quality")
                        if linkSwitched {
                            self.pushHostLockStateToClient()
                            self.upgradeCompactAppIconsIfNeeded(session: session)
                        }
                    }
                }
            case "relay_budget":
                guard let edge = evt.max_long_edge, let fps = evt.max_fps, let kbps = evt.max_bitrate_kbps else { return }
                let budget = RelayStreamBudget(maxLongEdge: Int(edge), maxFPS: Int(fps), maxBitrateKbps: Int(kbps),
                                               totalBitrateKbps: evt.total_bitrate_kbps.map(Int.init), cc: evt.cc ?? false)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard generation.current == session else { return }
                        self.captureManager.setRelayBudget(budget)
                    }
                }
            case "focus_window":
                DispatchQueue.main.async {
                    guard generation.current == session else { return }
                    self.captureManager.handleDesktopFocusUpdate(
                        focusedWindowID: evt.window_id ?? 0, occludedWindowIDs: Set(evt.occluded_window_ids ?? []),
                        hasVisibilityState: evt.has_visibility_state ?? false)
                }
            case "stream_quality":
                let qMode = StreamQualityMode(rawValue: evt.quality_mode ?? 0) ?? .auto
                let hevcUnsupported = evt.hevc_unsupported ?? false
                let cfg = ClientStreamQualityConfig(
                    mode: qMode,
                    maxLongEdge: Int(evt.max_long_edge ?? 0),
                    maxFPS: Int(evt.max_fps ?? 0),
                    maxBitrateKbps: Int(evt.max_bitrate_kbps ?? 0),
                    preferHEVC: (evt.prefer_hevc ?? false) && !hevcUnsupported,
                    hevcUnsupported: hevcUnsupported
                )
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard generation.current == session else { return }
                        self.captureManager.clientQuality = cfg
                    }
                }
            case "congestion_hint":
                let winID = evt.window_id ?? 0
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard generation.current == session else { return }
                        self.captureManager.handleCongestion(windowID: winID)
                    }
                }
            case "display_preview_subscription":
                DispatchQueue.main.async {
                    guard generation.current == session, self.hasActiveHostClient,
                          self.previewSubscription == nil, let id = evt.preview_id, id != 0 else { return }
                    self.previewSubscription = id
                    self.captureDisplayPreviews(session: session)
                }
            case "list_apps_req":
                let includeInstalled = evt.include_installed ?? false
                let watch = evt.watch ?? false
                DispatchQueue.main.async {
                    Task { @MainActor in
                        guard generation.current == session else { return }
                        if !includeInstalled { self.requestedRunningAppsSession = session }
                        self.pushHostScreenPowerStateToClient(hint: "ok")
                        if watch {
                            self.appLibraryCatalog.startWatching { [weak self] in
                                await self?.pushHostAppListChanges(session: session) ?? true
                            }
                        }
                        await self.pushHostAppListToClient(session: session, includeInstalled: includeInstalled)
                    }
                }
            case "mobile_viewport":
                let enabled = evt.enabled ?? false
                let cw = evt.canvas_width_pt ?? 540
                let ch = evt.canvas_height_pt ?? 960
                let dpr = evt.device_pixel_ratio ?? 2.0
                let prefBaseW = evt.preferred_base_width ?? 0
                let kind = evt.device_kind ?? "phone"
                let targetWinID = evt.target_window_id ?? 0
                let zoomDelta = evt.font_zoom_delta ?? 0
                let hasZoomOverride = evt.has_default_zoom_override ?? false
                let defZoom = evt.default_zoom_steps ?? 2
                let heightPolicy = evt.height_overflow_policy ?? 0
                let deferRestore = evt.defer_restore_until_disconnect ?? false
                let hasGraceOverride = evt.has_disconnect_grace_override ?? false
                let graceSecs = evt.disconnect_grace_secs ?? 15
                let forceRestoreAll = evt.force_restore_all ?? false
                DispatchQueue.main.async {
                    Task { @MainActor in
                        guard generation.current == session else { return }
                        await self.mobileViewportCoordinator.handleViewportRequest(
                            enabled: enabled,
                            canvasWidthPt: cw,
                            canvasHeightPt: ch,
                            devicePixelRatio: dpr,
                            preferredBaseWidth: prefBaseW,
                            deviceKind: kind,
                            targetWindowID: targetWinID,
                            fontZoomDelta: zoomDelta,
                            hasDefaultZoomOverride: hasZoomOverride,
                            defaultZoomSteps: defZoom,
                            heightOverflowPolicy: heightPolicy,
                            deferRestoreUntilDisconnect: deferRestore,
                            hasDisconnectGraceOverride: hasGraceOverride,
                            disconnectGraceSecs: graceSecs,
                            forceRestoreAll: forceRestoreAll,
                            keepDesktopVirtualDisplay: self.effectiveUseVirtualDisplay
                        )
                        guard generation.current == session else { return }
                        // In-place physical screen fitting never relocates open windows onto a virtual display.
                        self.inputInjector.setMobileViewportTarget(
                            onlyMobileWindow: false,
                            targetWindowID: 0
                        )
                        self.captureManager.onMobileViewportTargetReceived(enabled: enabled, targetWindowID: targetWinID)
                        await self.captureManager.syncNow()
                        if zoomDelta != 0 {
                            await self.pushHostAppListToClient(session: session)
                        }
                    }
                }
            case "app_action":
                let action = evt.action ?? 0
                let bid = evt.bundle_id ?? ""
                let pid = evt.pid ?? 0
                let winID = evt.window_id ?? 0
                DispatchQueue.main.async {
                    Task { @MainActor in
                        guard generation.current == session else { return }
                        await self.appLibraryCatalog.handleAppAction(
                            action: action,
                            bundleID: bid,
                            pid: pid,
                            windowID: winID,
                            captureManager: self.captureManager,
                            zoomCoordinator: self.mobileViewportCoordinator
                        )
                        let opening = (action == 0 || action == 1) && !bid.isEmpty
                        await self.pushHostAppListToClient(session: session, priorityIcon: opening ? bid : nil)
                    }
                }
            case "start_session":
                let bid = evt.bundle_id ?? ""
                let targetWin = evt.window_id ?? 0
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard generation.current == session else { return }
                        self.handleStartSessionWithUnlockGate(
                            bundleID: bid,
                            windowID: targetWin,
                            session: session
                        )
                    }
                }
            case "host_unlock_req":
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard generation.current == session else { return }
                        self.triggerOnHostAutoUnlock(
                            fromStartSession: false,
                            session: session
                        )
                    }
                }
            case "stop_session":
                if let winID = evt.window_id {
                    Task { @MainActor in
                        guard generation.current == session else { return }
                        self.pendingStartSessions.removeAll {
                            $0.windowID == winID || (winID == MultiWindowCaptureManager.fullDesktopWindowID &&
                                $0.bundleID == MultiWindowCaptureManager.fullDesktopBundleID &&
                                MultiWindowCaptureManager.extraDesktopIndex(of: $0.windowID) == nil)
                        }
                        let display = self.captureManager.streamingDisplayID(for: winID)
                        await self.captureManager.stopWindow(windowID: winID)
                        if let display, generation.current == session {
                            self.captureDisplayPreviews(session: session, only: display)
                        }
                    }
                }
            case "request_keyframe":
                let targetWinID = evt.window_id ?? 0
                Task { @MainActor in
                    guard generation.current == session else { return }
                    if SleepPreventer.isMainDisplayAsleep() {
                        _ = await self.sleepPreventer.ensureDisplayAwake()
                        guard generation.current == session else { return }
                        await self.captureManager.handleDisplayDidWake()
                        guard generation.current == session else { return }
                    }
                    await self.captureManager.requestClientKeyframe(windowID: targetWinID)
                }
            case "audio_control":
                let enabled = evt.audio_enabled ?? true
                let muteHost = evt.mute_host
                Task { @MainActor in
                    guard generation.current == session else { return }
                    self.clientRequestedAudioEnabled = enabled
                    self.clientRequestedMuteHost = muteHost
                    self.syncHostAudioPreferences()
                }
            case "mouse_interaction_mode":
                let mode = evt.mouse_mode ?? 0
                self.inputInjector.setRemoteMouseModeOverride(mode)
            case "host_screen_power_req":
                let wantOff = evt.screen_off ?? false
                Task { @MainActor in
                    guard generation.current == session else { return }
                    OpenUULogger.shared.info(
                        "PRIVACY",
                        "received host_screen_power_req screen_off=\(wantOff) allowed=\(self.allowPrivacyBlackScreen)"
                    )
                    if wantOff && !self.allowPrivacyBlackScreen {
                        self.pushHostScreenPowerStateToClient(hint: "disabled_on_host")
                        return
                    }
                    if wantOff {
                        PrivacyScreenManager.shared.setSessionHotkeyArmed(true)
                        PrivacyScreenManager.shared.enable(reason: "remote_request")
                    } else {
                        PrivacyScreenManager.shared.disable(
                            reason: "remote_request",
                            keepHotkeyArmed: self.hasActiveHostClient && self.allowPrivacyBlackScreen
                        )
                    }
                    self.pushHostScreenPowerStateToClient(hint: "ok")
                }
            case "clipboard_sync":
                let commitToken = self.inputInjector.beginPendingClipboardCommit()
                Task { @MainActor in
                    defer { commitToken.complete() }
                    await self.handleIncomingClipboardSync(
                        from: self.hostBridge,
                        hash: evt.content_hash ?? "",
                        clipKind: evt.clip_kind ?? 0,
                        text: evt.text,
                        blobID: evt.blob_id,
                        mimeType: evt.mime_type,
                        imageBase64: evt.image_b64
                    )
                }
            case "file_transfer_progress":
                if (evt.window_id ?? 0) == 0, let blobID = evt.blob_id, !blobID.isEmpty {
                    let state = evt.transfer_state ?? 0
                    if state == 1 {
                        self.inputInjector.noteClipboardFileTransferStarted(blobID: blobID)
                    } else if state == 3 {
                        self.inputInjector.noteClipboardFileTransferFinished(blobID: blobID)
                    }
                    let name = evt.filename
                    let received = evt.received_bytes ?? 0
                    let total = evt.total_bytes ?? 0
                    Task { @MainActor in
                        self.clipboardSync.handleRemoteFileTransferProgress(
                            blobID: blobID,
                            filename: name,
                            receivedBytes: received,
                            totalBytes: total,
                            state: state
                        )
                    }
                }
            case "file_drop":
                if let winID = evt.window_id, let path = evt.local_path, !path.isEmpty {
                    let url = URL(fileURLWithPath: path)
                    let blobID = evt.blob_id
                    if winID == 0, let blobID, !blobID.isEmpty {
                        self.inputInjector.noteClipboardFileTransferStarted(blobID: blobID)
                    }
                    Task { @MainActor in
                        if winID == 0 {
                            if let blobID, !blobID.isEmpty,
                               self.clipboardSync.handleRemoteFileBlobCompleted(blobID: blobID, url: url) {
                                self.inputInjector.noteClipboardFileTransferFinished(blobID: blobID)
                            } else {
                                self.enqueueClipboardFile(url, blobID: blobID, sourceBridge: self.hostBridge)
                            }
                        } else {
                            self.enqueueDroppedFileForPaste(windowID: winID, fileURL: url)
                        }
                    }
                }
            default:
                if let id = evt.window_id, evt.type == "scroll" || evt.type == "key" || evt.type == "text_commit" ||
                    (evt.type == "mouse" && (evt.event_type == 1 || evt.event_type == 3)) {
                    DispatchQueue.main.async {
                        guard generation.current == session else { return }
                        self.captureManager.notifyInputActivity(windowID: id, isScrollOnly: evt.type == "scroll")
                    }
                }
                self.inputInjector.handleControlEvent(evt)
            }
        }
    }

    private func configureCaptureManager(session: UInt64) {
        let generation = hostCaptureGeneration
        let hBridge = hostBridge
        captureManager.isEncodePaused = { hBridge.isEncodePaused(windowID: $0) }
        captureManager.onEncodedFrame = { codec, flags, winID, pts, w, h, data in
            generation.sendIfCurrent(session) {
                hBridge.sendVideoFrame(
                    codec: codec,
                    flags: flags,
                    windowID: winID,
                    timestampUS: pts,
                    width: w,
                    height: h,
                    data: data
                )
            }
        }
        captureManager.onEncodedAudio = { codec, flags, channels, sampleRate, ptsUS, data in
            generation.sendIfCurrent(session) {
                hBridge.sendAudioFrame(
                    codec: codec,
                    flags: flags,
                    channels: channels,
                    sampleRate: sampleRate,
                    timestampUS: ptsUS,
                    data: data
                )
            }
        }
        captureManager.onTopologyChanged = { [weak self] items in
            guard let self, generation.current == session else { return }
            self.activeStreamCount = items.count
            self.idleRelock.windowCountChanged(items.count)
            self.hostBridge.sendWindowTopology(items, generation: generation, session: session)
            if let firstNormal = items.first(where: { $0.kind == 0 }),
               self.mobileViewportCoordinator.activeSpec?.enabled == true,
               self.mobileViewportCoordinator.activeSpec?.targetWindowID == 0 {
                Task { @MainActor [weak self] in
                    guard generation.current == session else { return }
                    await self?.mobileViewportCoordinator.fitNewlyAdoptedWindowIfNeeded(windowID: firstNormal.window_id)
                    guard generation.current == session else { return }
                    await self?.captureManager.syncNow()
                }
            }
        }
        captureManager.virtualDisplayManager = virtualDisplayManager
        captureManager.useVirtualDisplayMode = false
        captureManager.dynamicResolutionEnabled = dynamicResolutionBoost
        captureManager.targetFPS = targetFPS
        captureManager.onStatus = { [weak self] msg in
            guard generation.current == session else { return }
            self?.statusLog = L10n.f("log.host_prefix", msg)
        }
        captureManager.onWindowContentInset = { [weak self] winID, inset in
            guard generation.current == session else { return }
            self?.inputInjector.setContentInset(for: winID, inset: inset)
        }
        captureManager.onDesktopDisplayChanged = { [weak self] windowID, displayID in
            guard generation.current == session else { return }
            self?.inputInjector.setDesktopDisplayID(displayID, for: windowID)
        }
        captureManager.onDisplaysTopologyChanged = { [weak self] in
            guard let self, generation.current == session else { return }
            Task { @MainActor [weak self] in
                guard let self, generation.current == session else { return }
                await self.pushHostAppListToClient(session: session, includeInstalled: false)
            }
        }
        let sp = sleepPreventer
        captureManager.ensureDisplayAwakeForCapture = {
            await sp.ensureDisplayAwake()
        }
        captureManager.isDisplayEffectivelyAsleep = {
            sp.isDisplayEffectivelyAsleep()
        }
    }

    private func setupSharedManagers() {
        configureCaptureManager(session: hostCaptureGeneration.current)
        syncHostAudioPreferences()
        _ = mobileViewportCoordinator
        mobileViewportCoordinator.onWindowFitted = { [weak self] winID in
            self?.captureManager.notifyWindowResized(windowID: winID)
            self?.captureManager.requestKeyframe(windowID: winID)
        }
        inputInjector.onBeforeCloseWindow = { [weak self] winID in
            Task { @MainActor [weak self] in
                self?.mobileViewportCoordinator.restoreBeforeClosing(windowID: UInt32(winID))
            }
        }
        virtualDisplayManager.onDisplayIDChanged = { [weak self] displayID in
            self?.inputInjector.setVirtualDisplayID(displayID)
            ClipboardFileProgressWindowController.shared.preferredDisplayID = displayID
        }
        let sp = sleepPreventer
        inputInjector.silentMode = silentClickMode
        inputInjector.hoverCursorSync = hoverCursorSync
        inputInjector.onUserInputActivity = {
            sp.wakeDisplay(force: false)
        }
        updateHostPowerAssertions()

        // Multi-host clipboard broadcast (local -> Host client + ALL connected remote Macs!)
        clipboardSync.isEnabled = clipboardSyncEnabled
        clipboardSync.onSendText = { [weak self] hash, text in
            guard let self else { return }
            if self.isHostRunning {
                self.hostBridge.sendClipboardText(hash: hash, text: text)
            }
            for sess in self.sessions.values where sess.phase.isConnected {
                sess.bridge.sendClipboardText(hash: hash, text: text)
            }
        }
        clipboardSync.onSendImage = { [weak self] hash, mime, data in
            guard let self else { return }
            if self.isHostRunning {
                self.hostBridge.sendClipboardImage(hash: hash, mimeType: mime, data: data)
            }
            for sess in self.sessions.values where sess.phase.isConnected {
                sess.bridge.sendClipboardImage(hash: hash, mimeType: mime, data: data)
            }
        }
        clipboardSync.onSendFiles = { [weak self] urls in
            guard let self else { return }
            for url in urls {
                if self.isHostRunning {
                    self.hostBridge.sendFileBlob(windowID: 0, x: 0, y: 0, fileURL: url)
                }
                for sess in self.sessions.values where sess.phase.isConnected {
                    sess.bridge.sendFileBlob(windowID: 0, x: 0, y: 0, fileURL: url)
                }
            }
            self.statusLog = L10n.f("log.clipboard_syncing_files", urls.count)
        }
        clipboardSync.onSendFileOffer = { [weak self] hash, offerID, items, urls in
            guard let self else { return }
            let metaJSON = (try? String(data: JSONEncoder().encode(items), encoding: .utf8)) ?? "[]"
            if self.isHostRunning {
                if self.hostBridge.peerSupportsLazyClipboardFiles {
                    self.hostBridge.sendClipboardFilesMeta(
                        hash: hash,
                        blobID: offerID,
                        mimeType: ClipboardSyncManager.fileOfferMimeType,
                        metaJSON: metaJSON
                    )
                } else {
                    for url in urls {
                        self.hostBridge.sendFileBlob(windowID: 0, x: 0, y: 0, fileURL: url)
                    }
                }
            }
            for sess in self.sessions.values where sess.phase.isConnected {
                if sess.bridge.peerSupportsLazyClipboardFiles {
                    sess.bridge.sendClipboardFilesMeta(
                        hash: hash,
                        blobID: offerID,
                        mimeType: ClipboardSyncManager.fileOfferMimeType,
                        metaJSON: metaJSON
                    )
                } else {
                    for url in urls {
                        sess.bridge.sendFileBlob(windowID: 0, x: 0, y: 0, fileURL: url)
                    }
                }
            }
            self.statusLog = L10n.f("log.clipboard_syncing_files", urls.count)
        }
        clipboardSync.onPullRemoteFiles = { [weak self] offerID, blobIDs in
            guard let self, let bridge = self.clipboardOfferBridges[offerID] else { return false }
            let json = (try? String(data: JSONEncoder().encode(blobIDs), encoding: .utf8)) ?? "[]"
            OpenUULogger.shared.info("CLIP", "pulling lazy clipboard files offer=\(offerID) count=\(blobIDs.count)")
            bridge.sendClipboardFilesMeta(
                hash: offerID,
                blobID: offerID,
                mimeType: ClipboardSyncManager.filePullMimeType,
                metaJSON: json
            )
            return true
        }
        clipboardSync.onCancelRemoteFilePull = { [weak self] blobID in
            self?.inputInjector.noteClipboardFileTransferFinished(blobID: blobID)
            OpenUUBridge.cancelFileBlob(blobID: blobID)
        }
        clipboardSync.onEmitPasteProgressMirror = { [weak self] offerID, payload in
            guard let self, let bridge = self.clipboardOfferBridges[offerID] else { return }
            guard let json = try? String(data: JSONEncoder().encode(payload), encoding: .utf8) else { return }
            bridge.sendClipboardFilesMeta(
                hash: payload.task_id,
                blobID: payload.task_id,
                mimeType: ClipboardSyncManager.fileProgressMimeType,
                metaJSON: json
            )
        }
        clipboardSync.onRequestCancelMirroredTask = { [weak self] taskID in
            guard let self, let bridge = self.mirroredTaskBridges.removeValue(forKey: taskID) else { return }
            bridge.sendClipboardFilesMeta(
                hash: taskID,
                blobID: taskID,
                mimeType: ClipboardSyncManager.fileCancelMimeType,
                metaJSON: "{}"
            )
        }
        clipboardSync.onStatusLog = { [weak self] msg in
            self?.statusLog = L10n.f("log.clipboard_prefix", msg)
        }

        notificationMonitor.setEnabled(notificationSyncEnabled)
        clientNotificationManager.isEnabled = notificationSyncEnabled
        notificationMonitor.onNotification = { [weak self] bid, title, subtitle, body in
            self?.hostBridge.sendNotification(bundleID: bid, title: title, subtitle: subtitle, body: body)
        }
        notificationMonitor.onBadgeChanged = { [weak self] bid, badgeText in
            self?.hostBridge.sendBadgeUpdate(bundleID: bid, badgeText: badgeText)
        }
        clientNotificationManager.onNotificationClicked = { [weak self] compositeBid, fallbackAppName in
            guard let self else { return }
            self.handleDockOrNotificationFocus(
                compositeKey: compositeBid,
                fallbackAppName: fallbackAppName,
                fromNotification: true
            )
        }
        MainPanelCoordinator.shared.onApplicationBecameActiveForPendingTransfer = { [weak self] in
            self?.dockProxyManager.completePendingActivationTransferIfNeeded() ?? false
        }
        MainPanelCoordinator.shared.onExplicitMainPanelRequested = { [weak self] in
            self?.dockProxyManager.clearPendingActivationTransfer()
        }
        MainPanelCoordinator.shared.onApplicationResignedActive = { [weak self] in
            self?.dockProxyManager.noteParentResignedActive()
        }

        inputInjector.onDebugLog = { [weak self] msg in
            Task { @MainActor in
                self?.statusLog = L10n.f("log.input_prefix", msg)
            }
        }
        inputInjector.onCursorKindChanged = { [weak self] kind in
            self?.hostBridge.sendCursorUpdate(kind: kind)
        }
        inputInjector.onWindowResized = { [weak self] winID in
            Task { @MainActor in
                self?.captureManager.notifyWindowResized(windowID: winID)
            }
        }
        inputInjector.onNormalWindowInteracted = { [weak self] winID in
            Task { @MainActor in
                self?.captureManager.notifyNormalWindowInteracted(windowID: winID)
            }
        }
        inputInjector.onWindowLeftClickReleased = { [weak self] winID, relX, relY, winSize in
            Task { @MainActor in
                self?.captureManager.notifyWindowLeftClickReleased(
                    windowID: winID,
                    relX: relX,
                    relY: relY,
                    winSize: winSize
                )
            }
        }
        inputInjector.onDragOutFilesDetected = { [weak self] urls in
            Task { @MainActor [weak self] in
                guard let self, self.isHostRunning else { return }
                for url in urls {
                    self.hostBridge.sendFileBlob(windowID: 0xFFFF_FFFE, x: 0, y: 0, fileURL: url)
                }
                self.statusLog = L10n.f("log.host_dragout_files", urls.count)
            }
        }

        // Route Dock proxy click / close / IPC events to the exact RemotePeerSession (`"<sessionID>::<subKey>"`)
        dockProxyManager.onFocusAppRequested = { [weak self] dockKey in
            self?.handleDockOrNotificationFocus(compositeKey: dockKey)
        }
        dockProxyManager.onCloseAppRequested = { [weak self] dockKey in
            self?.handleDockClose(compositeKey: dockKey)
        }
        dockProxyManager.onProxyConnected = { [weak self] dockKey in
            guard let self else { return }
            let parts = dockKey.components(separatedBy: "::")
            if let sid = parts.first, let sess = self.sessions[sid] {
                sess.handleProxyConnected(appKey: dockKey)
            }
        }
        dockProxyManager.onProxyControlMessage = { [weak self] dockKey, msg in
            guard let self else { return }
            let parts = dockKey.components(separatedBy: "::")
            if let sid = parts.first, let sess = self.sessions[sid] {
                sess.handleProxyControlMessage(appKey: dockKey, msg: msg)
            }
        }
    }

    // MARK: - Multi-Host Session Orchestration

    func currentWanConfigModel() -> WanConfigModel {
        WanConfigModel(
            coord_url: wanCoordURL.trimmingCharacters(in: .whitespacesAndNewlines),
            relay_url: wanRelayURL.trimmingCharacters(in: .whitespacesAndNewlines),
            relay_auth_token: wanRelayAuthToken.trimmingCharacters(in: .whitespacesAndNewlines),
            enable_public_fallback: wanEnablePublicFallback,
            allow_insecure_tls: wanAllowInsecureTLS,
            allow_direct_interface: wanAllowDirectInterface,
            allow_cross_subnet_lan: wanAllowCrossSubnetLan
        )
    }

    /// Connect to a saved device from the Device Book WITHOUT disconnecting any other active remote Macs!
    func connectDevice(_ device: ManagedRemoteDevice, autoOpenDesktop: Bool = false) {
        let cleanTarget = DeviceCodeFormatter.sanitizeForUse(device.target)
        let sess = ensureSession(for: device)
        sess.alias = device.alias
        sess.target = cleanTarget
        sess.port = device.port
        sess.bridge.setWanConfig(currentWanConfigModel())
        selectedSessionID = sess.id
        sess.connect(password: device.savedPassword, autoOpenDesktop: autoOpenDesktop)
    }

    func chooseTailscalePeer(_ peer: TailPeer) {
        prepareQuickConnect(target: peer.ip)
        selectedTab = .remoteHome
    }

    /// Quick-connect from the Home screen (`远程控制` tab). Automatically enrolls into Device Book on success!
    func connectFromQuickInput(autoOpenDesktop: Bool = false) {
        let rawTarget = DeviceCodeFormatter.sanitizeForUse(quickConnectTarget)
        guard !rawTarget.isEmpty else {
            statusLog = L10n.t("log.enter_target")
            return
        }
        let matched = deviceBook.findMatchingDevice(forTarget: rawTarget)
        let port = matched?.port ?? 39481
        let typedPW = quickConnectPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = !typedPW.isEmpty ? typedPW : (matched?.savedPassword ?? "")

        let device = deviceBook.addOrUpdateDevice(
            id: matched?.id,
            alias: matched?.alias ?? "",
            target: rawTarget,
            port: port,
            savedPassword: password,
            groupTag: matched?.groupTag ?? "常用",
            isFavorite: matched?.isFavorite ?? false,
            notes: matched?.notes ?? ""
        )
        let sess = ensureSession(for: device)
        sess.target = rawTarget
        sess.port = port
        sess.bridge.setWanConfig(currentWanConfigModel())
        selectedSessionID = sess.id
        sess.connect(password: password, autoOpenDesktop: autoOpenDesktop, asTyped: true)
        quickPassword.reset()
    }

    /// Connect directly to a LAN-discovered peer in 1 click.
    func connectDiscoveredPeer(_ peer: DiscoveredPeer, autoOpenDesktop: Bool = false) {
        let codeDigits = (peer.device_code ?? "").filter(\.isNumber)
        let epId = (peer.endpoint_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target: String
        if codeDigits.count == 9 {
            target = codeDigits
        } else if !epId.isEmpty {
            target = epId
        } else {
            target = peer.preferredIP
        }
        quickConnectTarget = target
        let dev = deviceBook.deviceForDiscovered(name: peer.device_name, endpointID: epId, target: target, port: peer.port)
        connectDevice(dev, autoOpenDesktop: autoOpenDesktop)
    }

    func disconnectSession(id: String) {
        guard let sess = sessions[id] else { return }
        notifyClipboardPeerDisconnected(bridge: sess.bridge)
        sess.disconnect()
        if selectedSessionID == id {
            selectedSessionID = connectedSessions.first?.id
        }
        reconcileClipboardSyncState()
        objectWillChange.send()
    }

    func disconnectAllClientSessions() {
        for sess in sessions.values where sess.phase.isConnected || sess.phase.isConnecting {
            sess.disconnect()
        }
        selectedSessionID = nil
        reconcileClipboardSyncState()
        statusLog = L10n.t("log.disconnected_all")
        objectWillChange.send()
    }

    func deleteManagedDevice(_ device: ManagedRemoteDevice) {
        if let sess = sessions.removeValue(forKey: device.id) {
            sess.disconnect()
        }
        activeSessionOrder.removeAll { $0 == device.id }
        if !device.remoteDeviceID.isEmpty {
            hostBridge.removeTrustedPeer(deviceID: device.remoteDeviceID)
            probeBridge.removeTrustedPeer(deviceID: device.remoteDeviceID)
        }
        deviceBook.removeDevice(id: device.id)
        if selectedSessionID == device.id {
            selectedSessionID = connectedSessions.first?.id
        }
        purgeDiagnosticsCache(for: device.id)
        statusLog = L10n.f("log.deleted_device", device.alias)
    }

    /// 重复条目并掉之后，清掉它们留下的空闲会话，并把选中项指到保留的那条。
    private func handleMergedDevices(removed: [String], kept: String) {
        for id in removed {
            sessions.removeValue(forKey: id)?.disconnect()
            activeSessionOrder.removeAll { $0 == id }
            if selectedSessionID == id {
                selectedSessionID = kept
            }
            purgeDiagnosticsCache(for: id)
        }
    }

    private func ensureSession(for device: ManagedRemoteDevice) -> RemotePeerSession {
        if let existing = sessions[device.id] {
            if !activeSessionOrder.contains(device.id) {
                activeSessionOrder.insert(device.id, at: 0)
            }
            return existing
        }
        nextSessionIndex += 1
        let sess = RemotePeerSession(
            id: device.id,
            sessionIndex: nextSessionIndex,
            alias: device.alias,
            target: device.target,
            port: device.port,
            dockProxyManager: dockProxyManager,
            wanConfig: currentWanConfigModel()
        )
        sess.savedKey = { [weak self, id = device.id] in
            self?.deviceBook.devices.first { $0.id == id }?.remoteKey ?? ""
        }
        sess.showDebugHUD = showDebugHUD
        sess.qualityMode = defaultQualityMode
        sess.singleWindowMouseMode = defaultSingleWindowMouseMode
        sess.onSingleWindowMouseModeChanged = { [weak self] mode in
            guard let self else { return }
            if self.defaultSingleWindowMouseMode != mode {
                self.defaultSingleWindowMouseMode = mode
            }
        }
        sess.onStateMutated = { [weak self] in
            guard let self else { return }
            self.reconcileClipboardSyncState()
            self.objectWillChange.send()
        }
        sess.onStatusLog = { [weak self] msg in
            self?.statusLog = msg
        }
        sess.onReauthPinNeeded = { [weak self] failedSess in
            guard let self else { return }
            self.prepareQuickConnect(target: DeviceCodeFormatter.formatInput(failedSess.target))
            self.selectedSessionID = failedSess.id
            self.objectWillChange.send()
        }
        sess.onDisconnected = { [weak self] disconnectedSess in
            self?.notifyClipboardPeerDisconnected(bridge: disconnectedSess.bridge)
        }
        sess.onConnected = { [weak self] connectedSess, remoteName, remoteDevID, remoteKey in
            guard let self else { return }
            self.reconcileClipboardSyncState()
            self.clipboardSync.resetPeerState(connectedSess.bridge)
            self.clientNotificationManager.requestPermissionIfNeeded()
            let saved = self.deviceBook.recordConnectedHost(
                existingID: connectedSess.id,
                remoteName: remoteName,
                remoteDeviceID: remoteDevID,
                remoteKey: remoteKey,
                target: connectedSess.target,
                port: connectedSess.port
            )
            if let ip = connectedSess.connectedTailIP {
                self.tailscale.remember(ip: ip, device: remoteDevID)
            }
            connectedSess.alias = saved.alias
            self.selectedSessionID = connectedSess.id
            self.refreshIdentitySnapshot()
            self.objectWillChange.send()
        }
        sess.onRemoteClipboard = { [weak self] srcSess, hash, kind, text, blobID, mime, imgB64 in
            Task { @MainActor in await self?.handleIncomingClipboardSync(
                from: srcSess.bridge,
                session: srcSess,
                hash: hash,
                clipKind: kind,
                text: text,
                blobID: blobID,
                mimeType: mime,
                imageBase64: imgB64
            ) }
        }
        sess.onRemoteClipboardFileProgress = { [weak self] blobID, filename, received, total, state in
            self?.clipboardSync.handleRemoteFileTransferProgress(
                blobID: blobID,
                filename: filename,
                receivedBytes: received,
                totalBytes: total,
                state: state
            )
        }
        sess.onRemoteClipboardFile = { [weak self, weak sess] url, blobID in
            guard let self else { return }
            if let blobID, !blobID.isEmpty,
               self.clipboardSync.handleRemoteFileBlobCompleted(blobID: blobID, url: url) {
                return
            }
            self.enqueueClipboardFile(url, blobID: blobID, sourceBridge: sess?.bridge)
        }
        sess.onBeforePasteShortcut = { [weak self, weak sess] in
            guard let self, let sess, sess.phase.isConnected else { return }
            await self.clipboardSync.syncNowIfChanged(target: sess.bridge)
        }
        sess.onPresentNotification = { [weak self] srcSess, bid, appTitle, title, subtitle, body, icon in
            guard let self else { return }
            let rawAppName = srcSess.remoteApps.first(where: { $0.bundle_id == bid })?.name ?? ""
            self.clientNotificationManager.presentRemoteNotification(
                bundleID: srcSess.dockKey(for: bid),
                appName: appTitle,
                rawAppName: rawAppName,
                title: title,
                subtitle: subtitle,
                body: body,
                icon: icon
            )
        }
        sess.onUpdateDockBadge = { [weak self] key, badge in
            guard let self, self.notificationSyncEnabled else { return }
            self.dockProxyManager.updateBadge(badge, for: key)
        }

        sessions[device.id] = sess
        activeSessionOrder.insert(device.id, at: 0)
        return sess
    }

    private func handleDockOrNotificationFocus(
        compositeKey: String,
        fallbackAppName: String = "",
        fromNotification: Bool = false
    ) {
        if fromNotification {
            MainPanelCoordinator.shared.cancelPendingAutoShowAndSuppressMainPanel(forNotificationClick: true)
        } else {
            MainPanelCoordinator.shared.markRemoteWindowFocusRequested()
        }

        guard let sep = compositeKey.range(of: "::") else {
            OpenUULogger.shared.warn("NOTIF", "invalid focus compositeKey=\(compositeKey)")
            return
        }
        let sessionID = String(compositeKey[..<sep.lowerBound])
        let subKey = String(compositeKey[sep.upperBound...])
        guard let sess = sessions[sessionID] else {
            OpenUULogger.shared.warn("NOTIF", "focus target session not found sid=\(sessionID) subKey=\(subKey)")
            return
        }

        if fromNotification {
            OpenUULogger.shared.info(
                "NOTIF",
                "routing click sid=\(sessionID) subKey=\(subKey) connected=\(sess.phase.isConnected) opened=\(sess.openedBundleIDs.contains(subKey))"
            )
        }

        guard sess.phase.isConnected else {
            OpenUULogger.shared.warn("NOTIF", "session disconnected on click sid=\(sessionID) subKey=\(subKey)")
            return
        }

        let matchedOpenedKey = sess.openedBundleIDs.first(where: { $0 == subKey })
            ?? sess.openedBundleIDs.first(where: { $0.caseInsensitiveCompare(subKey) == .orderedSame })

        if let openedKey = matchedOpenedKey {
            sess.focusWindows(subKey: openedKey, fallbackAppName: fallbackAppName, fromNotification: fromNotification)
        } else if subKey.hasPrefix("win-") {
            sess.focusWindows(subKey: subKey, fallbackAppName: fallbackAppName, fromNotification: fromNotification)
        } else if let app = sess.findRemoteApp(bundleID: subKey) {
            sess.openApp(app, fromNotification: fromNotification)
        } else if !subKey.isEmpty {
            sess.openAppByBundleID(subKey, fallbackName: fallbackAppName, fromNotification: fromNotification)
        }
    }

    private func handleDockClose(compositeKey: String) {
        let parts = compositeKey.components(separatedBy: "::")
        if parts.count == 2, let sess = sessions[parts[0]] {
            sess.closeWindows(subKey: parts[1])
            objectWillChange.send()
        }
    }

    // MARK: - Identity, Presence Probing & Host Control

    func refreshIdentitySnapshot(syncWanFields: Bool = false) {
        guard let snap = hostBridge.getIdentitySnapshot() else { return }
        if myFormattedDeviceCode != snap.formatted_code {
            myFormattedDeviceCode = snap.formatted_code
        }
        if myRawDeviceCode != snap.device_code {
            myRawDeviceCode = snap.device_code
        }
        if myHostTicket != snap.host_ticket {
            myHostTicket = snap.host_ticket
        }
        if isHostRunning && rawCoordStatus != snap.coord_status {
            rawCoordStatus = snap.coord_status
            let translated = L10n.translateCoreMessage(snap.coord_status)
            if coordStatusText != translated {
                coordStatusText = translated
            }
        }
        if lanDiscoverable != snap.lan_discoverable {
            lanDiscoverable = snap.lan_discoverable
        }
        // `SHARED_IDENTITIES` in openuu-core shares the same `DeviceIdentity` across `hostBridge`
        // and all `RemotePeerSession` bridges, so `snap.trusted_peers` is already authoritative.
        let mergedTrusted = snap.trusted_peers.sorted { $0.last_connected_ms > $1.last_connected_ms }
        if trustedPeers != mergedTrusted {
            trustedPeers = mergedTrusted
            deviceBook.syncFromTrustedPeers(mergedTrusted)
        }

        if syncWanFields {
            if wanCoordURL != snap.wan_config.coord_url {
                wanCoordURL = snap.wan_config.coord_url
            }
            if wanRelayURL != snap.wan_config.relay_url {
                wanRelayURL = snap.wan_config.relay_url
            }
            let nextToken = snap.wan_config.relay_auth_token ?? ""
            if wanRelayAuthToken != nextToken {
                wanRelayAuthToken = nextToken
            }
            if wanEnablePublicFallback != snap.wan_config.enable_public_fallback {
                wanEnablePublicFallback = snap.wan_config.enable_public_fallback
            }
            if wanAllowInsecureTLS != snap.wan_config.allow_insecure_tls {
                wanAllowInsecureTLS = snap.wan_config.allow_insecure_tls
            }
            let nextDirect = snap.wan_config.allow_direct_interface ?? true
            if wanAllowDirectInterface != nextDirect {
                wanAllowDirectInterface = nextDirect
            }
            let nextCross = snap.wan_config.allow_cross_subnet_lan ?? false
            if wanAllowCrossSubnetLan != nextCross {
                wanAllowCrossSubnetLan = nextCross
            }
        }
    }

    func probeAllSavedDevicesNow() {
        if tailscale.mode != .off && tailscale.only { return }
        let queries = deviceBook.devices.map { d in
            let matchedTrusted = trustedPeers.first { tp in
                (!d.remoteDeviceID.isEmpty && tp.device_id == d.remoteDeviceID)
                    || (!d.deviceCode.isEmpty && tp.device_code == d.deviceCode)
            }
            let savedKey = d.remoteKey ?? ""
            return DeviceProbeQueryModel(
                id: d.id,
                target: DeviceCodeFormatter.sanitizeForUse(d.target),
                pin: d.savedPassword,
                endpoint_id: savedKey.isEmpty ? matchedTrusted?.endpoint_id ?? "" : savedKey
            )
        }
        guard !queries.isEmpty else { return }
        probeBridge.probeDevicesOnline(queries)
    }

    @discardableResult
    func saveWanSettings(
        allowDirectInterface: Bool? = nil,
        allowCrossSubnetLan: Bool? = nil
    ) -> Bool {
        var cfg = currentWanConfigModel()
        let requestedDirect = allowDirectInterface ?? wanAllowDirectInterface
        let requestedCrossSubnet = allowCrossSubnetLan ?? wanAllowCrossSubnetLan
        let directChanged = requestedDirect != wanAllowDirectInterface
        let crossSubnetChanged = requestedCrossSubnet != wanAllowCrossSubnetLan
        cfg.allow_direct_interface = requestedDirect
        cfg.allow_cross_subnet_lan = requestedCrossSubnet
        guard hostBridge.setWanConfig(cfg) else {
            statusLog = L10n.t("log.wan_save_failed")
            return false
        }
        probeBridge.setWanConfig(cfg)
        diagBridge.setWanConfig(cfg)
        for sess in sessions.values {
            sess.bridge.setWanConfig(cfg)
        }
        refreshIdentitySnapshot(syncWanFields: true)
        probeAllSavedDevicesNow()
        if directChanged {
            statusLog = L10n.t("log.direct_interface_saved")
        } else if crossSubnetChanged {
            statusLog = L10n.t("log.wan_saved")
        } else {
            statusLog = isHostRunning
                ? L10n.t("log.wan_saved_restart")
                : L10n.t("log.wan_saved")
        }
        return true
    }

    func refreshLocalizedState() {
        if isHostRunning && !rawCoordStatus.isEmpty {
            coordStatusText = L10n.translateCoreMessage(rawCoordStatus)
        } else if !isHostRunning {
            coordStatusText = L10n.t("host.not_listening")
        }
        if ["就绪", "就緒", "Ready", "準備完了", "준비됨", "Bereit", "Listo", "Prêt", "Pronto", "Готово"].contains(statusLog) {
            statusLog = L10n.t("status.ready")
        }
        for sess in sessions.values {
            sess.refreshLocalizedStrings()
        }
        objectWillChange.send()
    }

    func copyMyDeviceCode() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(myFormattedDeviceCode, forType: .string)
        clipboardSync.ignoreCurrentPasteboardChange()
        statusLog = L10n.f("log.copied_code", myFormattedDeviceCode)
    }

    func copyInvitationBundle() {
        let invite = L10n.f("invite.template", myFormattedDeviceCode, hostPIN)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(invite, forType: .string)
        clipboardSync.ignoreCurrentPasteboardChange()
        statusLog = L10n.t("log.copied_invite")
    }

    func copyMyHostTicket() {
        refreshIdentitySnapshot()
        guard !myHostTicket.isEmpty else {
            statusLog = L10n.t("log.ticket_need_host")
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(myHostTicket, forType: .string)
        clipboardSync.ignoreCurrentPasteboardChange()
        statusLog = L10n.t("log.copied_ticket")
    }

    func regenerateHostPIN(strong: Bool = false) {
        hostPIN = hostBridge.generateAccessCode(strongAlphanumeric: strong)
    }

    func toggleHostService() {
        if isHostRunning {
            Task { await stopHostService() }
        } else {
            requestStartHost()
        }
    }

    /// Shows anti-fraud warning first (unless user opted out), then checks required macOS permissions before starting Host mode.
    func requestStartHost() {
        if !suppressAntiFraudWarning {
            showingAntiFraudSheet = true
            return
        }
        continueStartHostAfterWarning()
    }

    func confirmAntiFraudWarning(dontShowAgain: Bool) {
        if dontShowAgain {
            suppressAntiFraudWarning = true
        }
        antiFraudConfirmedForCurrentAttempt = true
        showingAntiFraudSheet = false

        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        if hasAllHostPermissions {
            antiFraudConfirmedForCurrentAttempt = false
            startHost()
        } else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.continueStartHostAfterWarning()
            }
        }
    }

    func cancelAntiFraudWarning() {
        antiFraudConfirmedForCurrentAttempt = false
        showingAntiFraudSheet = false
        statusLog = L10n.t("log.host_cancelled")
    }

    private func continueStartHostAfterWarning() {
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()

        if hasAllHostPermissions {
            startHost()
            return
        }

        permissionCheckFeedback = ""
        pendingStartHostAfterPermission = true
        showingPermissionGuideSheet = true
        statusLog = L10n.f("log.host_need_perms", missingHostPermissionSummary)

        // If Screen Recording was just granted in-session and SCShareableContent already works, re-verify asynchronously.
        if !hasEffectiveScreenRecordingPermission {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.pollPermissionsInGuideSheet(checkScreenCaptureKit: false)
            }
        }
    }

    func openPermissionGuide(startHostWhenReady: Bool = false) {
        refreshPermission()
        permissionCheckFeedback = ""
        pendingStartHostAfterPermission = startHostWhenReady
        showingPermissionGuideSheet = true
    }

    func dismissPermissionGuide() {
        showingPermissionGuideSheet = false
        pendingStartHostAfterPermission = false
        antiFraudConfirmedForCurrentAttempt = false
        permissionCheckFeedback = ""
    }

    func openScreenRecordingSettings() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        _ = InputInjector.hasAccessibilityPermission(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openNextMissingPermissionSettings() {
        if !hasEffectiveScreenRecordingPermission {
            openScreenRecordingSettings()
        } else if !hasAccessibilityPermission {
            openAccessibilitySettings()
        }
    }

    func pollPermissionsInGuideSheet(checkScreenCaptureKit: Bool = false) async {
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
        let preflight = CGPreflightScreenCaptureAccess()
        if preflight {
            hasScreenRecordingPermission = true
        } else if checkScreenCaptureKit {
            await checkDirectCapturePermission()
        }

        if hasAllHostPermissions {
            permissionCheckFeedback = ""
            let shouldStart = pendingStartHostAfterPermission
            pendingStartHostAfterPermission = false
            showingPermissionGuideSheet = false
            if shouldStart && !isHostRunning {
                if suppressAntiFraudWarning || antiFraudConfirmedForCurrentAttempt {
                    antiFraudConfirmedForCurrentAttempt = false
                    startHost()
                    statusLog = L10n.t("log.host_auto_started")
                } else {
                    try? await Task.sleep(for: .milliseconds(250))
                    showingAntiFraudSheet = true
                }
            }
        }
    }

    func recheckPermissionsAndStartIfReady() async {
        await pollPermissionsInGuideSheet(checkScreenCaptureKit: true)
        guard !hasAllHostPermissions else { return }

        switch (hasEffectiveScreenRecordingPermission, hasAccessibilityPermission) {
        case (false, false):
            permissionCheckFeedback = L10n.t("perm.feedback_both")
        case (false, true):
            permissionCheckFeedback = L10n.t("perm.feedback_screen")
        case (true, false):
            permissionCheckFeedback = L10n.t("perm.feedback_ax")
        case (true, true):
            permissionCheckFeedback = ""
        }
    }

    private var didPrepareForImmediateExit = false
    private var didRequestQuit = false

    /// Synchronously dismisses all modal sheets (which otherwise cause AppKit to silently veto `NSApp.terminate`)
    /// and tears down Host/Client resources before an in-place update, quit, or permission relaunch.
    func prepareForImmediateExit() {
        guard !didPrepareForImmediateExit else { return }
        didPrepareForImmediateExit = true
        updater.showingUpdateSheet = false
        showingPermissionGuideSheet = false
        showingAntiFraudSheet = false
        for win in NSApp.windows {
            if let sheet = win.attachedSheet {
                win.endSheet(sheet)
                sheet.orderOut(nil)
            }
        }
        stopHostAndEndSession(reason: "app_exit")
        sleepPreventer.releaseAll()
        captureManager.audioStreamer.stopSynchronously()
        for s in sessions.values {
            s.disconnect()
        }
        virtualDisplayManager.returnAllWindowsToMainDisplay()
        dockProxyManager.terminateAll()
    }

    /// Tears down resources and requests app termination, with a forced-exit fallback if AppKit
    /// silently vetoes or stalls `NSApp.terminate(nil)` (e.g. while a modal sheet or panel is open).
    func quitApplication(source: String) {
        guard !didRequestQuit else { return }
        didRequestQuit = true
        let pid = ProcessInfo.processInfo.processIdentifier
        OpenUULogger.shared.info("APP", "quit requested source=\(source) pid=\(pid)")
        OpenUULogger.shared.flush()
        prepareForImmediateExit()

        // Schedule fallbacks BEFORE NSApp.terminate(nil) so both silent veto and main-thread stalls are covered.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1500)) {
            OpenUULogger.shared.warn("APP", "NSApp.terminate did not exit within 1.5s; forcing exit pid=\(pid)")
            OpenUULogger.shared.flush()
            Darwin.exit(0)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(1800)) {
            Darwin._exit(0)
        }

        NSApp.terminate(nil)
    }

    func relaunchApplication() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundleURL = Bundle.main.bundleURL
        prepareForImmediateExit()

        if bundleURL.pathExtension == "app" {
            let escaped = bundleURL.path.replacingOccurrences(of: "'", with: "'\\''")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            proc.arguments = [
                "/bin/sh", "-c",
                "for _ in $(seq 1 15); do kill -0 \(pid) 2>/dev/null || break; sleep 0.1; done; /usr/bin/open -n '\(escaped)' || /usr/bin/open '\(escaped)'",
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        } else if let execPath = Bundle.main.executablePath {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: execPath)
            try? proc.run()
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(350)) {
            Darwin._exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) {
            NSApp.terminate(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) {
                Darwin.exit(0)
            }
        }
    }

    func startHost() {
        refreshPermission()
        let preferred = hostPIN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let result = hostBridge.startHost(port: hostPort, preferredPIN: preferred.isEmpty ? nil : preferred) else {
            statusLog = L10n.t("log.host_start_failed")
            return
        }
        hostPort = result.boundPort
        hostPIN = result.pin
        isHostRunning = true
        updateHostPowerAssertions()
        syncHostDiagState()
        refreshIdentitySnapshot()
        reconcileEffectiveCaptureScheme(reason: "host_started")
    }

    private func stopHostAndEndSession(reason: String) {
        // Stopping the bridge clears the peer without a client-disconnected callback.
        hostBridge.stopHost()
        hostCaptureGeneration.advance()
        endHostSession(reason: reason)
    }

    func stopHostService() async {
        stopHostAndEndSession(reason: "host_stopped")
        previewSubscription = nil
        cancelDisplayPreviews()
        isHostSessionPhysicalLan = false
        isVirtualDisplayFallbackForWan = false
        await mobileViewportCoordinator.restoreAll(destroyMobileVirtualDisplay: true)
        await captureManager.stopAll()
        activeStreamCount = 0
        hostLink = nil
        captureManager.setLink(.lan, rttMs: 0)
        sleepPreventer.releaseAll()
        inputInjector.setRemoteMouseModeOverride(nil)
        inputInjector.setMobileViewportTarget(onlyMobileWindow: false, targetWindowID: 0)
        inputInjector.setVirtualDisplayID(0)
        virtualDisplayManager.destroyVirtualDisplay()
        isHostRunning = false
        notificationMonitor.stop()
        reconcileClipboardSyncState()
        updateHostPowerAssertions()
        rawCoordStatus = ""
        coordStatusText = L10n.t("host.not_listening")
        statusLog = L10n.t("log.host_stopped")
        if !hasOpenUserWindows {
            probeBridge.setBackgroundIdle(true)
        } else {
            probeBridge.startDiscovery()
        }
    }

    private func stopAllHostStreams() {
        appLibraryCatalog.stopWatching()
        lastSentAppList = nil
        PrivacyScreenManager.shared.disable(reason: "stop_all_host_streams")
        captureManager.retire()
        activeStreamCount = 0
        if mobileViewportCoordinator.activeSpec?.enabled == true {
            mobileViewportCoordinator.scheduleDisconnectGraceRestore(
                seconds: mobileViewportCoordinator.configuredDisconnectGraceSeconds,
                keepDesktopVirtualDisplay: effectiveUseVirtualDisplay
            ) { [weak self] in
                guard let self else { return }
                self.inputInjector.setMobileViewportTarget(onlyMobileWindow: false, targetWindowID: 0)
                if !self.effectiveUseVirtualDisplay {
                    self.inputInjector.setVirtualDisplayID(0)
                }
            }
        } else {
            inputInjector.setMobileViewportTarget(onlyMobileWindow: false, targetWindowID: 0)
            if !effectiveUseVirtualDisplay {
                inputInjector.setVirtualDisplayID(0)
                virtualDisplayManager.destroyVirtualDisplay()
            }
        }
        statusLog = L10n.t("log.host_streams_stopped")
    }

    func refreshLaunchAtLoginStatus() {
        let st = LaunchAtLoginManager.currentStatus()
        launchAtLogin = (st == .enabled || st == .requiresApproval)
        launchAtLoginRequiresApproval = (st == .requiresApproval)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let result = LaunchAtLoginManager.setEnabled(enabled)
        refreshLaunchAtLoginStatus()
        switch result {
        case .success(let st):
            switch st {
            case .enabled:
                statusLog = L10n.t("log.launch_at_login_on")
            case .requiresApproval:
                statusLog = L10n.t("log.launch_at_login_approval")
            case .disabled:
                statusLog = L10n.t("log.launch_at_login_off")
            }
        case .failure(let err):
            statusLog = L10n.f("log.launch_at_login_failed", err.localizedDescription)
        }
    }

    func openLoginItemsSettings() {
        LaunchAtLoginManager.openSystemLoginItemsSettings()
    }

    func handleMainPanelAppear() {
        refreshPermission()
        refreshLaunchAtLoginStatus()
        startBackgroundServicesIfNeeded()
    }

    func startBackgroundServicesIfNeeded() {
        guard !didStartBackgroundServices else { return }
        didStartBackgroundServices = true
        refreshIdentitySnapshot(syncWanFields: true)
        if hasOpenUserWindows {
            startDiscovery()
        } else {
            probeBridge.setBackgroundIdle(true)
        }
        updater.startScheduledChecks()
        communityFeed.startScheduledRefresh()

        if autoStartHostOnLaunch && !isHostRunning {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.checkDirectCapturePermission()
                self.hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
                self.hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
                guard self.autoStartHostOnLaunch, !self.isHostRunning else { return }
                if self.hasAllHostPermissions {
                    self.startHost()
                    if self.isHostRunning {
                        self.statusLog = L10n.t("log.host_auto_started_on_launch")
                    }
                } else {
                    self.statusLog = L10n.t("log.host_autostart_need_perm")
                }
            }
        }
    }

    // MARK: - Link Health Diagnostics ("链路检测")

    func syncHostDiagState() {
        hostBridge.updateHostDiagState(
            activeStreams: UInt32(max(0, activeStreamCount)),
            targetFPS: UInt32(max(15, targetFPS)),
            dynamicResEnabled: dynamicResolutionBoost,
            hasScreenPermission: hasEffectiveScreenRecordingPermission,
            hasInputPermission: hasAccessibilityPermission
        )
    }

    var sortedDiagnosticDevices: [ManagedRemoteDevice] {
        deviceBook.devices.sorted(by: { (a: ManagedRemoteDevice, b: ManagedRemoteDevice) -> Bool in
            let aConn = sessions[a.id]?.phase.isConnected == true
            let bConn = sessions[b.id]?.phase.isConnected == true
            if aConn != bConn { return aConn && !bConn }
            let aOn = deviceBook.presenceByID[a.id]?.isOnline == true
            let bOn = deviceBook.presenceByID[b.id]?.isOnline == true
            if aOn != bOn { return aOn && !bOn }
            if a.isFavorite != b.isFavorite { return a.isFavorite && !b.isFavorite }
            return a.lastConnectedMs > b.lastConnectedMs
        })
    }

    var selectedDiagnosticDevice: ManagedRemoteDevice? {
        guard let id = diagSelectedDeviceID else { return nil }
        return deviceBook.devices.first(where: { $0.id == id })
    }

    func isDeviceTrusted(_ device: ManagedRemoteDevice) -> Bool {
        let cleanTarget = DeviceCodeFormatter.sanitizeForUse(device.target)
        return trustedPeers.contains { tp in
            (!device.remoteDeviceID.isEmpty && tp.device_id == device.remoteDeviceID)
                || (!device.deviceCode.isEmpty && tp.device_code == device.deviceCode)
                || (!cleanTarget.isEmpty && (tp.device_code == cleanTarget || tp.endpoint_id == cleanTarget || tp.device_id == cleanTarget))
        }
    }

    func canDiagnoseWithoutPasswordPrompt(_ device: ManagedRemoteDevice) -> Bool {
        if sessions[device.id]?.phase.isConnected == true {
            return true
        }
        if !device.savedPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return isDeviceTrusted(device)
    }

    /// Opens the Link Check tab focused on `device`. Never starts a probe; any cached report is shown as-is.
    func openLinkDiagnostics(for device: ManagedRemoteDevice) {
        selectedTab = .linkDiagnostics
        selectDeviceForDiagnostics(device, autoStart: false)
    }

    static func isDiagPasswordFailure(_ report: LinkDiagReportModel) -> Bool {
        guard !report.ok else { return false }
        let err = report.error.lowercased()
        return report.error.contains("密码") || err.contains("pin") || err.contains("password")
    }

    /// Focuses `device` in the Link Check pane. Does not cancel an in-flight probe for another device and
    /// does not wipe cached reports, so switching back to an already-tested device shows its last result.
    /// Probes only start from an explicit Start / Retest click (`autoStart` stays `false` on all selection paths).
    func selectDeviceForDiagnostics(_ device: ManagedRemoteDevice, autoStart: Bool = false) {
        let changed = diagSelectedDeviceID != device.id
        diagSelectedDeviceID = device.id
        if changed {
            diagOptimizationFeedback = ""
            diagPasswordInput = device.savedPassword
        }

        if diagIsRunning && diagTestingDeviceID == device.id {
            diagNeedsPasswordPrompt = false
            return
        }
        let isLive = sessions[device.id]?.phase.isConnected == true
        let cachedPwFailure = diagReportsByDeviceID[device.id].map(Self.isDiagPasswordFailure) ?? false
        diagNeedsPasswordPrompt = !canDiagnoseWithoutPasswordPrompt(device) || (cachedPwFailure && !isLive)
        if autoStart && !diagNeedsPasswordPrompt {
            startLinkDiagnostics()
        }
    }

    func purgeDiagnosticsCache(for deviceID: String) {
        if diagTestingDeviceID == deviceID {
            cancelLinkDiagnostics()
        }
        diagReportsByDeviceID.removeValue(forKey: deviceID)
        diagTelemetryByDeviceID.removeValue(forKey: deviceID)
        diagCheckedAtByDeviceID.removeValue(forKey: deviceID)
        if diagSelectedDeviceID == deviceID {
            diagSelectedDeviceID = nil
            diagNeedsPasswordPrompt = false
            diagPasswordInput = ""
            diagOptimizationFeedback = ""
        }
    }

    /// Cancels the in-flight probe (explicit Cancel click, or superseded by a new Start). Cached reports are kept.
    func cancelLinkDiagnostics() {
        diagRunToken &+= 1
        diagBridge.cancelDiagnosis()
        if let sid = activeDiagSessionID, let sess = sessions[sid] {
            sess.bridge.cancelDiagnosis()
        }
        activeDiagSessionID = nil
        diagIsRunning = false
        diagTestingDeviceID = nil
        diagStageKey = ""
        diagProgressValue = 0.0
    }

    private func storeDiagResult(
        _ report: LinkDiagReportModel,
        telemetry: VideoStreamTelemetry?,
        for deviceID: String
    ) {
        activeDiagSessionID = nil
        diagIsRunning = false
        diagTestingDeviceID = nil
        diagProgressValue = 1.0
        diagReportsByDeviceID[deviceID] = report
        if let telemetry {
            diagTelemetryByDeviceID[deviceID] = telemetry
        } else {
            diagTelemetryByDeviceID.removeValue(forKey: deviceID)
        }
        diagCheckedAtByDeviceID[deviceID] = Date()
    }

    func startLinkDiagnostics(explicitPassword: String? = nil) {
        guard let device = selectedDiagnosticDevice else { return }
        cancelLinkDiagnostics()
        diagOptimizationFeedback = ""
        let runToken = diagRunToken

        // Case 1: Active connected session -> run non-disruptive live diagnosis directly over `sess.bridge`
        if let sess = sessions[device.id], sess.phase.isConnected {
            diagNeedsPasswordPrompt = false
            diagIsRunning = true
            diagTestingDeviceID = device.id
            diagStageKey = "stage:latency"
            diagProgressValue = 0.35
            let startSnap = sess.primaryVideoTelemetry
            activeDiagSessionID = sess.id
            let targetID = device.id
            let started = sess.bridge.diagnoseActiveSession(
                onProgress: { [weak self] step in
                    Task { @MainActor [weak self] in
                        guard let self, self.diagRunToken == runToken, self.diagIsRunning else { return }
                        self.updateDiagStage(step)
                    }
                },
                onResult: { [weak self] report in
                    Task { @MainActor [weak self] in
                        // Store even if the user switched tabs/devices meanwhile; only a Cancel/new Start supersedes it.
                        guard let self, self.diagRunToken == runToken else { return }
                        self.storeDiagResult(report, telemetry: sess.primaryVideoTelemetry ?? startSnap, for: targetID)
                    }
                }
            )
            if !started {
                diagIsRunning = false
                diagTestingDeviceID = nil
                activeDiagSessionID = nil
            }
            return
        }

        if tailscale.mode != .off && tailscale.only {
            var report = LinkDiagReportModel()
            report.error = L10n.t("ts.liveOnly")
            storeDiagResult(report, telemetry: nil, for: device.id)
            return
        }

        // Case 2: Standalone probe against a saved device -> requires saved password, explicit password, or TrustedPeer
        let typed = (explicitPassword ?? diagPasswordInput).trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = device.savedPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePin = !typed.isEmpty ? typed : saved

        if effectivePin.isEmpty && !isDeviceTrusted(device) {
            diagNeedsPasswordPrompt = true
            return
        }

        if !typed.isEmpty && diagRememberPassword && typed != device.savedPassword {
            _ = deviceBook.addOrUpdateDevice(
                id: device.id,
                alias: device.alias,
                target: DeviceCodeFormatter.sanitizeForUse(device.target),
                port: device.port,
                savedPassword: typed,
                groupTag: device.groupTag,
                isFavorite: device.isFavorite,
                notes: device.notes
            )
        }

        diagNeedsPasswordPrompt = false
        diagIsRunning = true
        diagTestingDeviceID = device.id
        diagStageKey = "stage:handshake"
        diagProgressValue = 0.15
        diagBridge.setWanConfig(currentWanConfigModel())

        let cleanTarget = DeviceCodeFormatter.sanitizeForUse(device.target)
        let targetID = device.id
        let started = diagBridge.diagnoseDevice(
            key: device.remoteKey ?? "",
            savedTarget: cleanTarget,
            defaultPort: device.port,
            pin: effectivePin,
            onProgress: { [weak self] step in
                Task { @MainActor [weak self] in
                    guard let self, self.diagRunToken == runToken, self.diagIsRunning else { return }
                    self.updateDiagStage(step)
                }
            },
            onResult: { [weak self] report in
                Task { @MainActor [weak self] in
                    guard let self, self.diagRunToken == runToken else { return }
                    self.storeDiagResult(report, telemetry: nil, for: targetID)
                    if self.diagSelectedDeviceID == targetID && Self.isDiagPasswordFailure(report) {
                        self.diagNeedsPasswordPrompt = true
                    }
                }
            }
        )
        if !started {
            diagIsRunning = false
            diagTestingDeviceID = nil
        }
    }

    private func updateDiagStage(_ rawStep: String) {
        diagStageKey = rawStep
        switch rawStep {
        case "stage:handshake":
            diagProgressValue = 0.20
        case "stage:path":
            diagProgressValue = 0.38
        case "stage:latency":
            diagProgressValue = 0.58
        case "stage:bandwidth":
            diagProgressValue = 0.82
        case "stage:summary":
            diagProgressValue = 0.94
        default:
            break
        }
    }

    func applyDiagQualityOptimization(mode: StreamQualityMode, preferHEVC: Bool = true) {
        guard let device = selectedDiagnosticDevice else { return }
        let sess = ensureSession(for: device)
        sess.applyStreamQuality(mode: mode, preferHEVC: preferHEVC)
        let modeLabel: String = switch mode {
        case .high: L10n.t("diag.preset_high_name")
        case .locked: mode.shortLabel
        case .smooth: L10n.t("diag.preset_smooth_name")
        case .balanced: L10n.t("diag.preset_balanced_name")
        case .auto, .low: L10n.t("diag.preset_auto_name")
        }
        if sess.phase.isConnected {
            diagOptimizationFeedback = L10n.f("diag.opt_applied_live", modeLabel)
        } else {
            diagOptimizationFeedback = L10n.f("diag.opt_saved_next", modeLabel)
        }
        statusLog = diagOptimizationFeedback
    }

    /// Suspends UI polling timers, LAN mDNS browsing, and unused prewarmed relay endpoints
    /// whenever all OpenUU windows are closed (#55), and immediately resumes them on window open.
    func handleUserWindowVisibilityChanged(hasOpenWindows: Bool) {
        let changed = (hasOpenUserWindows != hasOpenWindows)
        hasOpenUserWindows = hasOpenWindows

        if hasOpenWindows {
            logEntries = OpenUULogger.shared.recentEntries(minLevel: .debug, limit: 400)
            probeBridge.setBackgroundIdle(false)
            if didStartBackgroundServices && (changed || discoveryTimer == nil) {
                startDiscovery()
                Task { @MainActor [weak self] in
                    await self?.communityFeed.refreshIfStale()
                }
            }
        } else {
            discoveryTimer?.invalidate()
            discoveryTimer = nil
            if didStartBackgroundServices {
                probeBridge.setBackgroundIdle(true)
            }
        }
    }

    func startDiscovery() {
        refreshIdentitySnapshot(syncWanFields: false)
        guard hasOpenUserWindows else {
            discoveryTimer?.invalidate()
            discoveryTimer = nil
            probeBridge.setBackgroundIdle(true)
            return
        }
        probeBridge.startDiscovery()
        let initialPeers = probeBridge.listPeers()
        if discoveredPeers != initialPeers {
            discoveredPeers = initialPeers
        }
        probeAllSavedDevicesNow()
        presenceTickCounter = 0
        discoveryTimer?.invalidate()
        discoveryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.hasOpenUserWindows || MenuBarAndDockCoordinator.hasOpenUserWindows() else {
                    self.discoveryTimer?.invalidate()
                    self.discoveryTimer = nil
                    self.probeBridge.setBackgroundIdle(true)
                    return
                }
                let nextPeers = self.probeBridge.listPeers()
                if self.discoveredPeers != nextPeers {
                    self.discoveredPeers = nextPeers
                }
                if self.isHostRunning {
                    self.refreshIdentitySnapshot(syncWanFields: false)
                }
                self.presenceTickCounter += 1
                // Poll WAN online status every 120s (60 * 2s) and only when a window is visible,
                // using a single batched `/v1/resolve-batch` request to preserve public quota.
                if self.presenceTickCounter % 60 == 0 {
                    self.probeAllSavedDevicesNow()
                }
            }
        }
    }

    func revokeTrustedPeer(_ peer: TrustedPeerModel) {
        tailscale.forget(device: peer.device_id)
        hostBridge.removeTrustedPeer(deviceID: peer.device_id)
        probeBridge.removeTrustedPeer(deviceID: peer.device_id)
        for s in sessions.values {
            s.bridge.removeTrustedPeer(deviceID: peer.device_id)
        }
        refreshIdentitySnapshot()
        statusLog = L10n.f("log.revoked_trust", peer.device_name)
    }

    func setLanDiscoverable(_ enabled: Bool) {
        if !hostBridge.setLanDiscoverable(enabled) {
            statusLog = L10n.t("log.lan_discoverable_failed")
        }
        refreshIdentitySnapshot()
    }

    func setPeerAutoUnlock(_ peer: TrustedPeerModel, allowed: Bool) {
        if !hostBridge.setPeerAutoUnlock(deviceID: peer.device_id, allowed: allowed) {
            statusLog = L10n.f("log.peer_auto_unlock_failed", peer.device_name)
        }
        refreshIdentitySnapshot()
        pushHostLockStateToClient()
    }

    // MARK: - Permissions, Display & Diagnostics

    func refreshPermission() {
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
        let preflight = CGPreflightScreenCaptureAccess()
        if preflight || hasDirectCapturePermission {
            hasScreenRecordingPermission = true
            Task { await checkDirectCapturePermission() }
        } else {
            hasScreenRecordingPermission = false
            hasDirectCapturePermission = false
        }
    }

    func checkDirectCapturePermission() async {
        do {
            _ = try await WindowCatalog.fetchWindows()
            hasDirectCapturePermission = true
            hasScreenRecordingPermission = true
        } catch {
            hasDirectCapturePermission = false
        }
    }

    func applyCaptureScheme() {
        reconcileEffectiveCaptureScheme(reason: "user_changed")
    }

    func reconcileEffectiveCaptureScheme(reason: String) {
        if captureScheme == .virtualDisplay && isHostRunning && hasActiveHostClient && !isHostSessionPhysicalLan {
            let wasFallback = isVirtualDisplayFallbackForWan
            isVirtualDisplayFallbackForWan = true
            let neededTeardown = captureManager.useVirtualDisplayMode
                || (virtualDisplayManager.isActive && !virtualDisplayManager.isMobileViewportActive)
            captureManager.useVirtualDisplayMode = false
            inputInjector.setVirtualDisplayID(0)
            if virtualDisplayManager.isActive && !virtualDisplayManager.isMobileViewportActive {
                virtualDisplayManager.destroyVirtualDisplay()
            }
            if (!wasFallback && reason == "link_quality") || reason == "user_changed" || neededTeardown {
                statusLog = L10n.t("log.virtual_display_lan_only_fallback")
            }
            if neededTeardown {
                Task { @MainActor [weak self] in
                    await self?.captureManager.syncNow()
                }
            }
            return
        }

        isVirtualDisplayFallbackForWan = false

        if effectiveUseVirtualDisplay {
            let alreadyActive = captureManager.useVirtualDisplayMode && virtualDisplayManager.isActive
            captureManager.useVirtualDisplayMode = true
            captureManager.isRelocationPaused = false
            if !alreadyActive {
                let ok = virtualDisplayManager.ensureVirtualDisplay()
                statusLog = ok
                    ? L10n.t("log.virtual_display_on")
                    : L10n.t("log.virtual_display_fallback")
                if !ok {
                    captureManager.useVirtualDisplayMode = false
                    inputInjector.setVirtualDisplayID(0)
                } else {
                    inputInjector.setVirtualDisplayID(virtualDisplayManager.displayID)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let ready = await self.virtualDisplayManager.ensureVirtualDisplayReady()
                        if ready && self.effectiveUseVirtualDisplay {
                            self.inputInjector.setVirtualDisplayID(self.virtualDisplayManager.displayID)
                            await self.captureManager.syncNow()
                        }
                    }
                }
            }
        } else {
            let wasIsolating = captureManager.useVirtualDisplayMode
                || (virtualDisplayManager.isActive && !virtualDisplayManager.isMobileViewportActive)
            captureManager.useVirtualDisplayMode = false
            captureManager.isRelocationPaused = false
            inputInjector.setVirtualDisplayID(0)
            if virtualDisplayManager.isActive && !virtualDisplayManager.isMobileViewportActive {
                virtualDisplayManager.destroyVirtualDisplay()
            }
            if reason == "user_changed" {
                statusLog = (captureScheme == .virtualDisplay)
                    ? L10n.t("log.virtual_display_armed_lan_only")
                    : L10n.t("log.main_display_restored")
            }
            if wasIsolating {
                Task { @MainActor [weak self] in
                    await self?.captureManager.syncNow()
                }
            }
        }
    }

    func returnWindowsToMainDisplay() {
        captureManager.isRelocationPaused = true
        inputInjector.setVirtualDisplayID(0)
        virtualDisplayManager.destroyVirtualDisplay()
        statusLog = L10n.t("log.virtual_display_destroyed")
    }

    private func handleIncomingClipboardSync(
        from bridge: OpenUUBridge,
        session: RemotePeerSession? = nil,
        hash: String,
        clipKind: Int32,
        text: String?,
        blobID: String?,
        mimeType: String?,
        imageBase64: String?
    ) async {
        if clipKind == 2 {
            let mime = (mimeType ?? "").lowercased()
            if mime == ClipboardSyncManager.fileOfferMimeType {
                guard let offerID = blobID, !offerID.isEmpty,
                      let data = text?.data(using: .utf8),
                      let items = try? JSONDecoder().decode([ClipboardFileOfferItem].self, from: data),
                      !items.isEmpty else {
                    return
                }
                clipboardOfferBridges[offerID] = bridge
                clipboardOfferBridgeOrder.append(offerID)
                if clipboardOfferBridgeOrder.count > 8 {
                    let evicted = clipboardOfferBridgeOrder.removeFirst()
                    clipboardOfferBridges.removeValue(forKey: evicted)
                }
                clipboardSync.applyRemoteClipboardFileOffer(hash: hash, offerID: offerID, items: items, sourceBridge: bridge)
            } else if mime == ClipboardSyncManager.filePullMimeType {
                guard let offerID = blobID, !offerID.isEmpty else { return }
                let requestedIDs: [String]
                if let data = text?.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode([String].self, from: data) {
                    requestedIDs = decoded
                } else {
                    requestedIDs = []
                }
                switch clipboardSync.resolveLocalOfferFiles(offerID: offerID, requestedBlobIDs: requestedIDs) {
                case .ok(let filesToSend):
                    OpenUULogger.shared.info("CLIP", "serving lazy clipboard pull offer=\(offerID) files=\(filesToSend.count)")
                    for entry in filesToSend {
                        bridge.sendFileBlob(windowID: 0, x: 0, y: 0, fileURL: entry.url, blobID: entry.blobID)
                    }
                case .unavailable(let code, let detail):
                    OpenUULogger.shared.warn("CLIP", "rejected lazy clipboard pull offer=\(offerID) code=\(code) detail=\(detail)")
                    let payload = ClipboardFileErrorPayload(code: code, detail: detail)
                    let errJSON = (try? String(data: JSONEncoder().encode(payload), encoding: .utf8)) ?? "{\"code\":\"offer_expired\",\"detail\":\"\"}"
                    bridge.sendClipboardFilesMeta(
                        hash: offerID,
                        blobID: offerID,
                        mimeType: ClipboardSyncManager.fileErrorMimeType,
                        metaJSON: errJSON
                    )
                }
            } else if mime == ClipboardSyncManager.fileErrorMimeType {
                guard let offerID = blobID, !offerID.isEmpty else { return }
                if let data = text?.data(using: .utf8),
                   let payload = try? JSONDecoder().decode(ClipboardFileErrorPayload.self, from: data) {
                    clipboardSync.handleRemoteFilePullError(offerID: offerID, code: payload.code, detail: payload.detail)
                } else {
                    clipboardSync.handleRemoteFilePullError(offerID: offerID, code: "generic", detail: "")
                }
            } else if mime == ClipboardSyncManager.fileProgressMimeType {
                guard let data = text?.data(using: .utf8),
                      let payload = try? JSONDecoder().decode(ClipboardFileProgressMirrorPayload.self, from: data) else {
                    return
                }
                // Only display the mirrored panel locally when controlling in single-window mode
                // (in full-desktop mode, the host's own floating panel is already visible in the stream).
                let shouldDisplay = (session != nil) && !(session?.isFullDesktopOpen ?? true)
                if payload.phase == "show" && shouldDisplay {
                    mirroredTaskBridges[payload.task_id] = bridge
                } else if payload.phase == "closed" || payload.phase == "failed" {
                    mirroredTaskBridges.removeValue(forKey: payload.task_id)
                }
                clipboardSync.applyMirroredProgress(payload, shouldDisplayPanel: shouldDisplay)
            } else if mime == ClipboardSyncManager.fileCancelMimeType {
                guard let taskID = blobID, !taskID.isEmpty else { return }
                clipboardSync.cancelActivePasteTaskIfMatching(taskID: taskID)
            }
            return
        }

        await clipboardSync.applyRemoteClipboard(
            hash: hash,
            clipKind: clipKind,
            text: text,
            mimeType: mimeType,
            imageBase64: imageBase64,
            sourceBridge: bridge
        )
    }

    private func notifyClipboardPeerDisconnected(bridge: OpenUUBridge) {
        let matchingOfferIDs = Set(clipboardOfferBridges.compactMap { ($0.value === bridge) ? $0.key : nil })
        if !matchingOfferIDs.isEmpty {
            for oid in matchingOfferIDs {
                clipboardOfferBridges.removeValue(forKey: oid)
            }
            clipboardOfferBridgeOrder.removeAll { matchingOfferIDs.contains($0) }
            clipboardSync.handlePeerDisconnected(forOfferIDs: matchingOfferIDs)
        }
        let matchingMirroredIDs = mirroredTaskBridges.compactMap { ($0.value === bridge) ? $0.key : nil }
        for tid in matchingMirroredIDs {
            mirroredTaskBridges.removeValue(forKey: tid)
            clipboardSync.failMirroredTaskOnDisconnect(taskID: tid)
        }
    }

    private func enqueueClipboardFile(_ fileURL: URL, blobID: String? = nil, sourceBridge: OpenUUBridge? = nil) {
        let key: UInt32 = 0
        var batch = pendingDroppedFiles[key] ?? []
        let isBatchUpdate = !batch.isEmpty
        if !batch.contains(fileURL) {
            batch.append(fileURL)
        }
        pendingDroppedFiles[key] = batch

        // Apply immediately so Cmd+V never waits on a debounce timer; subsequent files arriving
        // within the 400ms batch window are appended and re-applied as the full multi-file selection.
        Task { @MainActor in
            await self.clipboardSync.applyRemoteClipboardFiles(batch, isBatchUpdate: isBatchUpdate, sourceBridge: sourceBridge)
            if let blobID { self.inputInjector.noteClipboardFileTransferFinished(blobID: blobID) }
        }

        pendingDropTasks[key]?.cancel()
        pendingDropTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.pendingDropTasks.removeValue(forKey: key)
            self.pendingDroppedFiles.removeValue(forKey: key)
        }
    }

    private func enqueueDroppedFileForPaste(windowID: UInt32, fileURL: URL) {
        pendingDroppedFiles[windowID, default: []].append(fileURL)
        pendingDropTasks[windowID]?.cancel()
        pendingDropTasks[windowID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard let self, !Task.isCancelled else { return }
            self.pendingDropTasks.removeValue(forKey: windowID)
            guard let urls = self.pendingDroppedFiles.removeValue(forKey: windowID), !urls.isEmpty else { return }

            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(urls as [NSURL])
            self.clipboardSync.ignoreCurrentPasteboardChange(forFiles: urls)
            self.inputInjector.pasteDroppedFiles(windowID: CGWindowID(windowID), fileURLs: urls)
            self.statusLog = L10n.f("log.host_pasted_dropped", urls.count)
        }
    }

    private func cancelDisplayPreviews() {
        for task in previewTasks.values { task.cancel() }
        previewTasks.removeAll()
    }

    /// 控制端收到新的显示器列表会清空预览，所以要先发列表再补截图。
    private func sendAppListAndRefreshPreviews(_ apps: [RemoteAppSummary], session: UInt64) {
        hostBridge.sendAppList(apps)
        if previewRefresh.didSendAppList(apps) {
            captureDisplayPreviews(session: session)
        }
    }

    private func captureDisplayPreviews(session: UInt64, only displayID: CGDirectDisplayID? = nil,
                                        after delay: Duration = .zero) {
        let locked = screenLockMonitor.isScreenLocked
        guard let id = previewSubscription, hasActiveHostClient, hasEffectiveScreenRecordingPermission,
              !locked || displayID == nil else { return }
        let displays = MultiWindowCaptureManager.enumeratePhysicalDisplays(excluding: virtualDisplayManager.displayID)
        for display in displays where displayID == nil || displayID == display.displayID {
            let key = display.displayID
            previewTasks[key]?.cancel()
            previewTasks[key] = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                defer { if !Task.isCancelled { self.previewTasks[key] = nil } }
                if delay > .zero { try? await Task.sleep(for: delay) }
                let data: Data?
                if locked {
                    guard let screen = NSScreen.screens.first(where: {
                        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == key
                    }), let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return }
                    data = await ScreenCaptureEngine.wallpaperPreview(url)
                } else {
                    data = await ScreenCaptureEngine.displayPreview(key)
                }
                guard let jpeg = data, !Task.isCancelled,
                      self.hostCaptureGeneration.current == session, self.hasActiveHostClient,
                      self.screenLockMonitor.isScreenLocked == locked, self.previewSubscription == id,
                      MultiWindowCaptureManager.enumeratePhysicalDisplays(excluding: self.virtualDisplayManager.displayID)
                        .contains(display) else { return }
                self.hostCaptureGeneration.sendIfCurrent(session) {
                    let selector = display.selectorWindowID | (locked ? DisplayPreviews.wallpaperFlag : 0)
                    self.hostBridge.sendDisplayPreview(jpeg, selector: selector, id: id)
                }
            }
        }
    }

    private func upgradeCompactAppIconsIfNeeded(session: UInt64) {
        guard !appIconPolicy.useCompactIcons(on: hostLink?.tier) else { return }
        Task { @MainActor in
            guard hostCaptureGeneration.current == session,
                  appIconPolicy.takeUpgrade(session: session, tier: hostLink?.tier) else { return }
            await pushHostAppListToClient(session: session)
        }
    }

    private func pushHostAppListToClient(session: UInt64, includeInstalled: Bool = false,
                                         unsolicited: Bool = false, priorityIcon: String? = nil) async {
        // A controller can request the running list while the display wakes or
        // ScreenCaptureKit enumerates windows. Only suppress our own greeting,
        // never an explicit refresh or a response to an app / zoom action.
        let compact = !includeInstalled && appIconPolicy.useCompactIcons(on: hostLink?.tier)
        let greeting = compact && unsolicited
        guard hostCaptureGeneration.current == session,
              !greeting || requestedRunningAppsSession != session else { return }
        let apps = await appLibraryCatalog.buildAppList(
            includeInstalled: includeInstalled,
            compactIcons: compact,
            priorityIcon: priorityIcon,
            zoomCoordinator: mobileViewportCoordinator,
            virtualDisplayID: virtualDisplayManager.displayID
        )
        guard hostCaptureGeneration.current == session,
              !greeting || requestedRunningAppsSession != session else { return }
        if !includeInstalled, !compact, appIconPolicy.useCompactIcons(on: hostLink?.tier) {
            // The path fell back to relay during enumeration. Keep the control stream bounded.
            await pushHostAppListToClient(session: session, priorityIcon: priorityIcon)
            return
        }
        notificationMonitor.updateWatchedApps(
            apps.filter { !$0.is_installed_only && $0.bundle_id != MultiWindowCaptureManager.fullDesktopBundleID }
                .map { ($0.bundle_id, $0.name) }
        )
        if compact {
            let iconBytes = apps.reduce(0) { $0 + ($1.icon_png_b64?.utf8.count ?? 0) }
            let jsonBytes = (try? JSONEncoder().encode(apps).count) ?? 0
            OpenUULogger.shared.info("HOST", "app_list compact=true count=\(apps.count) icon_b64_bytes=\(iconBytes) json_bytes=\(jsonBytes)")
        }
        sendAppListAndRefreshPreviews(apps, session: session)
        if !includeInstalled { lastSentAppList = (session, apps) }
        appIconPolicy.sent(session: session, compact: compact)
        // The first link report can also arrive while buildAppList awaits window enumeration.
        if compact { upgradeCompactAppIconsIfNeeded(session: session) }
    }

    /// Sends the list again only when an app or window really came or went. The client already has
    /// the icons of everything it was told about, so just the new apps carry one.
    private func pushHostAppListChanges(session: UInt64) async -> Bool {
        guard hostCaptureGeneration.current == session else {
            return true
        }
        // The first full list is still being put together.
        guard let previous = lastSentAppList, previous.session == session else { return false }
        let known = Set(previous.apps.map(\.bundle_id))
        let running = NSWorkspace.shared.runningApplications
        let newcomer = running.last { $0.activationPolicy == .regular && !known.contains($0.bundleIdentifier ?? "") }?.bundleIdentifier
        var apps = await appLibraryCatalog.buildAppList(
            includeInstalled: false,
            compactIcons: appIconPolicy.useCompactIcons(on: hostLink?.tier),
            priorityIcon: newcomer,
            zoomCoordinator: mobileViewportCoordinator,
            virtualDisplayID: virtualDisplayManager.displayID
        )
        guard hostCaptureGeneration.current == session,
              RemoteAppSummary.membership(of: apps) != RemoteAppSummary.membership(of: previous.apps) else { return true }
        for index in apps.indices where known.contains(apps[index].bundle_id) {
            apps[index].icon_png_b64 = nil
        }
        notificationMonitor.updateWatchedApps(
            apps.filter { $0.bundle_id != MultiWindowCaptureManager.fullDesktopBundleID }.map { ($0.bundle_id, $0.name) }
        )
        lastSentAppList = (session, apps)
        sendAppListAndRefreshPreviews(apps, session: session)
        return true
    }

    func copyDiagnosticLogs() {
        let connDesc = connectedSessions.map { "\($0.alias)(\($0.openWindowCount)w)" }.joined(separator: ",")
        let role = [
            isHostRunning ? "Host(port=\(hostPort), streams=\(activeStreamCount))" : nil,
            !connDesc.isEmpty ? "MultiClient[\(connDesc)]" : nil,
        ].compactMap { $0 }.joined(separator: " + ")
        let perms = "Screen=\(hasScreenRecordingPermission), Direct=\(hasDirectCapturePermission), AX=\(hasAccessibilityPermission)"
        let snapshot = "savedDevices=\(deviceBook.devices.count) activeSessions=\(connectedHostCount) totalWindows=\(totalOpenRemoteWindows)"
        let report = OpenUULogger.shared.buildDiagnosticReport(
            appVersion: AppVersion.display,
            roleSummary: role.isEmpty ? "Idle" : role,
            schemeSummary: captureScheme.rawValue,
            permissionsSummary: perms,
            stateSnapshot: snapshot,
            minLevel: selectedLogLevel
        )
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(report, forType: .string)
        clipboardSync.ignoreCurrentPasteboardChange()
        statusLog = L10n.t("log.copied_diag")
    }

    func revealLogFileInFinder() {
        let url = OpenUULogger.shared.logFileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(OpenUULogger.shared.logDirectoryURL)
        }
    }

    func clearDiagnosticLogs() {
        OpenUULogger.shared.clear()
        logEntries.removeAll()
        statusLog = L10n.t("log.cleared_diag")
    }
}

/// Coordinates showing & focusing OpenUU's main control panel window whenever the user clicks the OpenUU icon
/// in the macOS Dock (even while remote `RemoteProxyNSWindow` windows are visible in the same process), while
/// preserving direct clicks on remote windows and clicks on per-app Dock proxy icons.
@MainActor
final class MainPanelCoordinator {
    static let shared = MainPanelCoordinator()
    static let mainPanelSceneID = "main-panel"
    static let mainPanelWindowIdentifier = NSUserInterfaceItemIdentifier("openuu.main.panel")

    private enum AutoOpenPriorState {
        case none
        case closed
        case minimized
    }

    private nonisolated static let clickStateLock = NSLock()
    private nonisolated(unsafe) static var lastNotificationClickTime: CFAbsoluteTime = 0

    weak var mainPanelWindow: NSWindow?
    private var retainedMainPanelWindow: NSWindow?
    private weak var configuredAppState: AppState?
    var openMainScene: (() -> Void)?
    var onApplicationBecameActiveForPendingTransfer: (() -> Bool)?
    var onExplicitMainPanelRequested: (() -> Void)?
    var onApplicationResignedActive: (() -> Void)?

    private var lastRemoteFocusRequestAt: CFAbsoluteTime = 0
    private var lastBecameActiveAt: CFAbsoluteTime = 0
    private var hasFinishedInitialLaunch = false
    private var pendingAutoShowTask: Task<Void, Never>?
    private var showMainPanelGeneration: UInt64 = 0
    private var lastAutoOpenedPanelAt: CFAbsoluteTime = 0
    private var mainPanelStateBeforeAutoOpen: AutoOpenPriorState = .none
    private var tuckMainPanelOnResignUntil: CFAbsoluteTime = 0

    nonisolated static func noteNotificationClickReceivedNonisolated() {
        clickStateLock.lock()
        lastNotificationClickTime = CFAbsoluteTimeGetCurrent()
        clickStateLock.unlock()
    }

    nonisolated static func wasNotificationClickRecentlyReceived(within seconds: CFAbsoluteTime = 0.8) -> Bool {
        clickStateLock.lock()
        let dt = CFAbsoluteTimeGetCurrent() - lastNotificationClickTime
        clickStateLock.unlock()
        return dt <= seconds
    }

    func markInitialLaunchFinished() {
        hasFinishedInitialLaunch = true
    }

    func markRemoteWindowFocusRequested() {
        lastRemoteFocusRequestAt = CFAbsoluteTimeGetCurrent()
        pendingAutoShowTask?.cancel()
        pendingAutoShowTask = nil
    }

    func wasRemoteWindowFocusRecentlyRequested(within seconds: CFAbsoluteTime = 0.55) -> Bool {
        (CFAbsoluteTimeGetCurrent() - lastRemoteFocusRequestAt) <= seconds
    }

    /// Cancels any deferred main-panel auto-open and, if this notification click briefly caused
    /// OpenUU's main panel to open or rise above other apps, restores or tucks it back cleanly
    /// while focus transfers to the target remote app's proxy window.
    func cancelPendingAutoShowAndSuppressMainPanel(forNotificationClick: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        lastRemoteFocusRequestAt = now
        showMainPanelGeneration &+= 1
        pendingAutoShowTask?.cancel()
        pendingAutoShowTask = nil

        guard forNotificationClick else { return }

        if now - lastAutoOpenedPanelAt <= 1.2, mainPanelStateBeforeAutoOpen != .none {
            let prior = mainPanelStateBeforeAutoOpen
            lastAutoOpenedPanelAt = 0
            mainPanelStateBeforeAutoOpen = .none
            if let win = resolveMainPanelWindow() {
                switch prior {
                case .closed:
                    win.orderOut(nil)
                case .minimized:
                    win.miniaturize(nil)
                case .none:
                    break
                }
            }
            return
        }

        // If OpenUU was just brought to the foreground solely to deliver this notification click
        // (rather than already being active while the user was looking at the main panel),
        // gently tuck the main panel back once focus hands off to the remote app proxy.
        if !NSApp.isActive || (now - lastBecameActiveAt <= 1.0) {
            tuckMainPanelOnResignUntil = now + 2.5
        }
    }

    func configure(state: AppState) {
        self.configuredAppState = state
    }

    @discardableResult
    private func ensureManagedMainPanelWindow() -> NSWindow? {
        if let existing = resolveMainPanelWindow() {
            return existing
        }
        guard let state = configuredAppState else {
            openMainScene?()
            return resolveMainPanelWindow()
        }

        let hosting = NSHostingController(rootView: WorkspaceMainView(state: state))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.identifier = Self.mainPanelWindowIdentifier
        win.title = L10n.t("brand.name")
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.contentMinSize = NSSize(width: 880, height: 590)
        win.contentViewController = hosting
        if !win.setFrameUsingName("OpenUUMainPanelWindow") {
            win.setContentSize(NSSize(width: 980, height: 660))
            win.center()
        }
        win.setFrameAutosaveName("OpenUUMainPanelWindow")
        retainedMainPanelWindow = win
        mainPanelWindow = win
        return win
    }

    func registerMainPanelWindow(_ window: NSWindow?) {
        guard let window, !(window is RemoteProxyNSWindow) else { return }
        window.identifier = Self.mainPanelWindowIdentifier
        mainPanelWindow = window
    }

    private func resolveMainPanelWindow() -> NSWindow? {
        if let cached = mainPanelWindow, !(cached is RemoteProxyNSWindow) {
            return cached
        }
        if let tagged = NSApp.windows.first(where: { $0.identifier == Self.mainPanelWindowIdentifier && !($0 is RemoteProxyNSWindow) }) {
            mainPanelWindow = tagged
            return tagged
        }
        if let candidate = NSApp.windows.first(where: {
            !($0 is RemoteProxyNSWindow) &&
            !($0 is NSPanel) &&
            $0.level == .normal &&
            $0.styleMask.contains(.titled)
        }) {
            candidate.identifier = Self.mainPanelWindowIdentifier
            mainPanelWindow = candidate
            return candidate
        }
        return nil
    }

    /// Returns `true` if the user activated `OpenUU` by clicking or tapping directly inside a visible remote proxy window.
    /// Note: `NSWindow.windowNumber(at:belowWindowWithWindowNumber:)` queries global WindowServer Z-order across ALL apps
    /// (including macOS Dock at layer 20), so if `topWinNum` belongs to a visible `RemoteProxyNSWindow`, the pointer is
    /// guaranteed to be directly over that unoccluded remote window (even for MacBook trackpad tap-to-click where
    /// `NSEvent.pressedMouseButtons` is already `0` by the time `applicationDidBecomeActive` fires).
    func isUserClickingRemoteProxyWindow() -> Bool {
        let mouseScreenPt = NSEvent.mouseLocation
        let topWinNum = NSWindow.windowNumber(at: mouseScreenPt, belowWindowWithWindowNumber: 0)
        if topWinNum > 0,
           NSApp.windows.contains(where: { ($0 is RemoteProxyNSWindow) && $0.isVisible && $0.windowNumber == topWinNum }) {
            return true
        }
        return false
    }

    /// Returns `true` when the cursor is inside a visible macOS Dock gutter (bottom, left, or right
    /// outside `screen.visibleFrame`, and below the top menu bar), distinguishing genuine OpenUU Dock
    /// icon clicks from NotificationCenter banner clicks (`kAEReopenApplication`).
    private func isPointerInDockRegion() -> Bool {
        let pt = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pt) }) ?? NSScreen.main else {
            return false
        }
        let vis = screen.visibleFrame
        return pt.y < vis.maxY && !vis.contains(pt)
    }

    private func scheduleDeferredAutoShowMainPanel(delayMilliseconds: Int = 180) {
        pendingAutoShowTask?.cancel()
        pendingAutoShowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard let self, !Task.isCancelled else { return }
            self.pendingAutoShowTask = nil
            guard NSApp.isActive else { return }
            if self.onApplicationBecameActiveForPendingTransfer?() == true {
                self.cancelPendingAutoShowAndSuppressMainPanel(forNotificationClick: true)
                return
            }
            if self.wasRemoteWindowFocusRecentlyRequested()
                || Self.wasNotificationClickRecentlyReceived()
                || self.isUserClickingRemoteProxyWindow() {
                return
            }
            self.showMainPanel(isAutoTriggered: true)
        }
    }

    func handleApplicationDidBecomeActive() {
        lastBecameActiveAt = CFAbsoluteTimeGetCurrent()
        guard hasFinishedInitialLaunch else { return }
        guard NSApp.activationPolicy() == .regular else { return }

        // If a notification click already queued a remote app activation transfer before OpenUU
        // finished becoming active, complete the cooperative yield right now (while NSApp.isActive == true)
        // and never open OpenUU's main control panel.
        if onApplicationBecameActiveForPendingTransfer?() == true {
            cancelPendingAutoShowAndSuppressMainPanel(forNotificationClick: true)
            return
        }

        if wasRemoteWindowFocusRecentlyRequested()
            || Self.wasNotificationClickRecentlyReceived()
            || isUserClickingRemoteProxyWindow() {
            return
        }
        // Respect macOS native Cmd+Tab window restoration: if any OpenUU window (remote proxy
        // or main panel) is already visible, let macOS surface the most recently used one.
        // Clicking the OpenUU Dock icon still explicitly opens/surfaces the main panel via
        // `applicationShouldHandleReopen`.
        let hasVisibleWindow = NSApp.windows.contains { win in
            win.isVisible && !win.isMiniaturized && (
                (win is RemoteProxyNSWindow) ||
                win.identifier == Self.mainPanelWindowIdentifier
            )
        }
        if !hasVisibleWindow {
            // Defer auto-opening briefly so a macOS Notification banner click (whose `didReceive`
            // callback arrives shortly after activation) cancels it without flashing the main panel.
            scheduleDeferredAutoShowMainPanel(delayMilliseconds: 180)
        }
    }

    func handleApplicationReopen(hasVisibleWindows: Bool) {
        if isPointerInDockRegion() {
            showMainPanel(isAutoTriggered: false)
            return
        }
        if onApplicationBecameActiveForPendingTransfer?() == true {
            cancelPendingAutoShowAndSuppressMainPanel(forNotificationClick: true)
            return
        }
        if wasRemoteWindowFocusRecentlyRequested() || Self.wasNotificationClickRecentlyReceived() {
            return
        }
        if NSApp.activationPolicy() == .accessory {
            showMainPanel(isAutoTriggered: false)
            return
        }
        scheduleDeferredAutoShowMainPanel(delayMilliseconds: 180)
    }

    func handleApplicationDidResignActive() {
        pendingAutoShowTask?.cancel()
        pendingAutoShowTask = nil
        onApplicationResignedActive?()
        if CFAbsoluteTimeGetCurrent() <= tuckMainPanelOnResignUntil {
            tuckMainPanelOnResignUntil = 0
            if let win = resolveMainPanelWindow(), win.isVisible && !win.isMiniaturized {
                win.orderBack(nil)
            }
        }
    }

    func showMainPanel(isAutoTriggered: Bool = false) {
        pendingAutoShowTask?.cancel()
        pendingAutoShowTask = nil
        showMainPanelGeneration &+= 1
        let gen = showMainPanelGeneration

        if isAutoTriggered {
            let priorWin = resolveMainPanelWindow()
            if priorWin?.isMiniaturized == true {
                mainPanelStateBeforeAutoOpen = .minimized
            } else if priorWin?.isVisible != true {
                mainPanelStateBeforeAutoOpen = .closed
            } else {
                mainPanelStateBeforeAutoOpen = .none
            }
            lastAutoOpenedPanelAt = CFAbsoluteTimeGetCurrent()
        } else {
            lastAutoOpenedPanelAt = 0
            mainPanelStateBeforeAutoOpen = .none
            tuckMainPanelOnResignUntil = 0
            onExplicitMainPanelRequested?()
        }

        MenuBarAndDockCoordinator.shared.prepareForShowingWindow()
        NSApp.activate(ignoringOtherApps: true)
        if let win = ensureManagedMainPanelWindow() {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            MenuBarAndDockCoordinator.shared.reconcileActivationPolicy()
            return
        }
        openMainScene?()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.showMainPanelGeneration == gen, let win = self.resolveMainPanelWindow() else { return }
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            MenuBarAndDockCoordinator.shared.reconcileActivationPolicy()
        }
    }
}

@MainActor
enum OpenUUApplicationRunner {
    private static var retainedDelegate: OpenUUAppDelegate?

    static func runMain() -> Never {
        let app = NSApplication.shared
        terminateExistingInstancesIfNeeded()
        let delegate = OpenUUAppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
        Darwin.exit(0)
    }

    private static func isProcessGone(_ app: NSRunningApplication) -> Bool {
        if app.isTerminated { return true }
        let pid = app.processIdentifier
        guard pid > 0 else { return true }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    /// Ensures only a single OpenUU instance runs at a time by gracefully terminating any older
    /// instance sharing our bundle identifier (escalating to `forceTerminate()` after 3 seconds)
    /// before initializing app state or starting host services.
    private static func terminateExistingInstancesIfNeeded() {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter {
            $0.processIdentifier != currentPID && !isProcessGone($0)
        }
        guard !others.isEmpty else { return }

        let pidList = others.map { String($0.processIdentifier) }.joined(separator: ",")
        OpenUULogger.shared.info(
            "STARTUP",
            "Found \(others.count) existing instance(s) of \(bundleID) (pids=\(pidList)); requesting graceful termination"
        )

        for app in others {
            _ = app.terminate()
        }

        let gracefulDeadline = ProcessInfo.processInfo.systemUptime + 3.0
        while ProcessInfo.processInfo.systemUptime < gracefulDeadline {
            if others.allSatisfy({ isProcessGone($0) }) {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        let stillRunning = others.filter { !isProcessGone($0) }
        if !stillRunning.isEmpty {
            let remainingPIDs = stillRunning.map { String($0.processIdentifier) }.joined(separator: ",")
            OpenUULogger.shared.warn(
                "STARTUP",
                "Existing instance(s) did not exit within 3.0s (pids=\(remainingPIDs)); force terminating"
            )
            for app in stillRunning {
                if !app.forceTerminate() {
                    let pid = app.processIdentifier
                    if pid > 0 {
                        _ = kill(pid, SIGKILL)
                    }
                }
            }

            let forceDeadline = ProcessInfo.processInfo.systemUptime + 1.0
            while ProcessInfo.processInfo.systemUptime < forceDeadline {
                if stillRunning.allSatisfy({ isProcessGone($0) }) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }

            let survivors = stillRunning.filter { !isProcessGone($0) }
            if !survivors.isEmpty {
                let survivorPIDs = survivors.map { String($0.processIdentifier) }.joined(separator: ",")
                OpenUULogger.shared.warn(
                    "STARTUP",
                    "Existing instance(s) still running after forceTerminate (pids=\(survivorPIDs))"
                )
            }
        }

        OpenUULogger.shared.info(
            "STARTUP",
            "Single-instance takeover finished (self pid=\(currentPID), replaced pids=\(pidList))"
        )
    }
}

@MainActor
final class OpenUUAppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    private var languageObserver: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        LaunchOriginDetector.captureCurrentAppleEventIfLoginLaunch()
        // Pre-apply `.accessory` before AppKit finishes startup when background Dock-hiding is enabled,
        // preventing any transient Dock icon bounce during silent Login Item startup.
        if state.hideDockInBackground {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
        }
        rebuildMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchOriginDetector.captureCurrentAppleEventIfLoginLaunch()
        ClientNotificationManager.shared.configureDelegateOnLaunch()
        if Bundle.main.bundleURL.pathExtension != "app", let icon = IconCompositor.rawAppIcon {
            NSApp.applicationIconImage = icon
        }

        languageObserver = NotificationCenter.default.addObserver(
            forName: .openuuLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildMainMenu()
            }
        }

        MainPanelCoordinator.shared.configure(state: state)
        MenuBarAndDockCoordinator.shared.configure(state: state)
        state.startBackgroundServicesIfNeeded()

        let startSilently = LaunchOriginDetector.shouldStartSilentlyInBackground(
            prefs: state.backgroundPresencePrefs
        )
        if startSilently {
            OpenUULogger.shared.info("STARTUP", "Silent login/background launch in menu bar mode (Dock hidden, no main window)")
            MenuBarAndDockCoordinator.shared.reconcileActivationPolicy()
        } else {
            MainPanelCoordinator.shared.showMainPanel(isAutoTriggered: false)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) {
            MainPanelCoordinator.shared.markInitialLaunchFinished()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainPanelCoordinator.shared.handleApplicationReopen(hasVisibleWindows: flag)
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainPanelCoordinator.shared.handleApplicationDidBecomeActive()
    }

    func applicationDidResignActive(_ notification: Notification) {
        MainPanelCoordinator.shared.handleApplicationDidResignActive()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        let pid = ProcessInfo.processInfo.processIdentifier
        OpenUULogger.shared.info("APP", "applicationWillTerminate pid=\(pid)")
        state.prepareForImmediateExit()
        OpenUULogger.shared.flush()
    }

    // MARK: - Native AppKit Main Menu

    private func rebuildMainMenu() {
        let mainMenu = NSMenu()

        // 1. Application Menu ("SoloPane" / "串门")
        let brandName = L10n.t("brand.name")
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: brandName)

        let aboutItem = NSMenuItem(
            title: L10n.t("menu.about_app"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L10n.t("menubar.open_settings"),
            action: #selector(handleMenuOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: L10n.f("menu.hide_app", brandName),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: L10n.t("menu.hide_others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: L10n.t("menu.show_all"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(showAllItem)

        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.t("menubar.quit"),
            action: #selector(handleMenuQuit),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        // 2. Standard Edit Menu (enables ⌘Z / ⇧⌘Z / ⌘X / ⌘C / ⌘V / ⌘A in all SwiftUI TextFields)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // 3. Window Menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L10n.t("menu.window"))

        let closeWindowItem = NSMenuItem(
            title: "Close Window",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        windowMenu.addItem(closeWindowItem)

        let minimizeItem = NSMenuItem(
            title: L10n.t("menu.minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(minimizeItem)

        let zoomItem = NSMenuItem(
            title: L10n.t("menu.zoom"),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(zoomItem)

        windowMenu.addItem(.separator())

        let openMainItem = NSMenuItem(
            title: L10n.t("menu.open_main_panel"),
            action: #selector(handleMenuOpenMainPanel),
            keyEquivalent: "0"
        )
        openMainItem.keyEquivalentModifierMask = [.command]
        openMainItem.target = self
        windowMenu.addItem(openMainItem)
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func handleMenuOpenMainPanel() {
        MainPanelCoordinator.shared.showMainPanel(isAutoTriggered: false)
    }

    @objc private func handleMenuOpenSettings() {
        state.selectedTab = .generalSettings
        MainPanelCoordinator.shared.showMainPanel(isAutoTriggered: false)
    }

    @objc private func handleMenuQuit() {
        state.quitApplication(source: "main_menu")
    }
}
