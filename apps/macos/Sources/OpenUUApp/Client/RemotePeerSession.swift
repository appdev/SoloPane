import AppKit
import Foundation
import ImageIO

/// Session-only thumbnails. Never put desktop images in the persistent app icon cache.
struct DisplayPreviews {
    static let wallpaperFlag: UInt32 = 1 << 31
    private(set) var id: UInt64?
    private(set) var images: [UInt32: NSImage] = [:]

    mutating func subscribe() -> UInt64? {
        guard id == nil else { return nil }
        let token = UInt64.random(in: 1 ... UInt64.max)
        id = token
        return token
    }

    mutating func clearImages() { images.removeAll() }

    mutating func receive(_ event: ControlEventMessage, displays: [HostDisplayOptionSnapshot], locked: Bool) {
        guard let id, event.preview_id == id, let raw = event.window_id,
              (raw & Self.wallpaperFlag != 0) == locked else { return }
        let selector = raw & ~Self.wallpaperFlag
        guard displays.contains(where: { $0.windowID == selector }),
              let encoded = event.image_b64, encoded.utf8.count <= 43_692,
              let data = Data(base64Encoded: encoded), data.count <= 32 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, (1...480).contains(width),
              let height = info[kCGImagePropertyPixelHeight] as? Int, (1...480).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        images[selector] = NSImage(cgImage: image, size: .zero)
    }
}

struct RemoteWindowVisibility: Equatable {
    private(set) var focusedID: UInt32 = 0
    private(set) var occluded = Set<UInt32>()

    mutating func update(id: UInt32, focused: Bool, hidden: Bool, closed: Bool = false) {
        if hidden && !closed { occluded.insert(id) } else { occluded.remove(id) }
        // Switching to a local app leaves the last visible remote window at full rate.
        if closed || hidden {
            if focusedID == id { focusedID = 0 }
        } else if focused {
            focusedID = id
        }
    }
}

enum RemoteSessionPhase: Equatable {
    case idle
    case connecting
    case connected
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var errorReason: String? {
        if case .error(let msg) = self { return msg }
        return nil
    }
}

/// Represents ONE independent remote Host connection so a single OpenUU Client can simultaneously connect to,
/// monitor, and control MULTIPLE remote Macs side-by-side without window ID or Dock icon collisions!
struct OpenPaneItem: Identifiable, Equatable {
    let id: String       // subKey (e.g. bundleID, "desktop", or "win-<id>")
    let appName: String
    let title: String
    let bundleID: String?
    let isFullDesktop: Bool
}

@MainActor
final class RemotePeerSession: ObservableObject, Identifiable {
    let id: String
    let sessionIndex: Int
    let bridge: OpenUUBridge
    let dockProxyManager: DockProxyManager
    let audioPlayer = AudioStreamPlayer()

    @Published var alias: String
    @Published var target: String
    @Published var port: UInt16
    @Published var phase: RemoteSessionPhase = .idle
    @Published var connectingStartedAt: Date?
    @Published private(set) var link: SessionLink?
    var linkBadge: String { link?.badge ?? (phase.isConnecting ? L10n.t("status.handshaking") : "") }
    @Published var statusMessage: String = L10n.t("status.disconnected")
    @Published var remoteHostName: String = ""
    @Published var remotePeerOS: String = ""
    @Published var hostScreenPower = HostScreenPowerSnapshot()
    @Published var hostLockState = HostLockStateSnapshot()
    @Published var remoteDisplays: [HostDisplayOptionSnapshot] = []
    @Published private(set) var displayPreviews = DisplayPreviews()
    @Published var activeDisplayWindowID: UInt32 = MultiWindowCaptureManager.fullDesktopWindowID
    @Published var remoteApps: [RemoteAppSummary] = []
    /// Apps shown on the device page, in an order that does not follow focus changes on the remote side.
    @Published private(set) var runningApps: [RemoteAppSummary] = []
    @Published private(set) var justOpenedApps: Set<String> = []
    /// The remote side streams several displays at once and sends app list changes by itself.
    @Published private(set) var supportsMultiDisplay = false
    private var lostDisplay: (index: Int, at: CFAbsoluteTime)?
    @Published var openWindowCount: Int = 0
    @Published var openPanes: [OpenPaneItem] = []
    @Published var qualityMode: StreamQualityMode = .auto
    @Published var singleWindowMouseMode: SingleWindowMouseMode = .full
    var onSingleWindowMouseModeChanged: ((SingleWindowMouseMode) -> Void)?
    @Published var preferHEVC: Bool = true
    @Published var latestVideoTelemetryByWindow: [UInt32: VideoStreamTelemetry] = [:]

    var primaryVideoTelemetry: VideoStreamTelemetry? {
        if let desk = latestVideoTelemetryByWindow[MultiWindowCaptureManager.fullDesktopWindowID]
            ?? latestVideoTelemetryByWindow.first(where: { MultiWindowCaptureManager.isDesktopWindow($0.key) })?.value {
            return desk
        }
        return latestVideoTelemetryByWindow.values.max(by: {
            ($0.logicalWidth * $0.logicalHeight) < ($1.logicalWidth * $1.logicalHeight)
        })
    }

    func applyStreamQuality(mode: StreamQualityMode, preferHEVC: Bool = true) {
        self.qualityMode = mode
        self.preferHEVC = preferHEVC
        broadcastToSessionProxies(ParentToProxyControl(kind: .setQualityMode, uint32Value: mode.rawValue))
        if phase.isConnected {
            bridge.sendStreamQuality(
                qualityMode: mode.rawValue,
                preferHEVC: preferHEVC,
                hevcUnsupported: false
            )
            for winID in windowToDockKey.keys where !locallyClosedWindows.contains(winID) {
                bridge.requestKeyframe(windowID: winID)
            }
        }
        onStateMutated?()
    }

    func applySingleWindowMouseMode(_ mode: SingleWindowMouseMode, notifyOwner: Bool = true) {
        self.singleWindowMouseMode = mode
        broadcastToSessionProxies(ParentToProxyControl(kind: .setMouseMode, mouseMode: mode.rawValue))
        if phase.isConnected {
            bridge.sendMouseInteractionMode(mode: mode)
        }
        if notifyOwner {
            onSingleWindowMouseModeChanged?(mode)
        }
        onStateMutated?()
    }
    @Published var isAudioMuted: Bool = false {
        didSet {
            audioPlayer.setMuted(isAudioMuted)
            broadcastToSessionProxies(ParentToProxyControl(kind: .setAudioMuted, boolValue: isAudioMuted))
            if phase.isConnected {
                bridge.sendAudioControl(enabled: !isAudioMuted, muteHost: muteHostSpeakers)
            }
        }
    }
    @Published var muteHostSpeakers: Bool = true {
        didSet {
            if phase.isConnected {
                bridge.sendAudioControl(enabled: !isAudioMuted, muteHost: muteHostSpeakers)
            }
        }
    }

    var autoOpenFullDesktopOnConnect: Bool = false
    private var lastConnectUsedEmptyPassword: Bool = false
    var onReauthPinNeeded: ((RemotePeerSession) -> Void)?
    var showDebugHUD: Bool = false {
        didSet {
            broadcastToSessionProxies(ParentToProxyControl(kind: .setDebugHUD, boolValue: showDebugHUD))
        }
    }

    private var isWanMode: Bool = false
    var knownWindows: [UInt32: WindowTopologyItem] = [:]
    var locallyClosedWindows: Set<UInt32> = []
    var compositedIcons: [String: NSImage] = [:]
    private var iconPeerID = ""
    private var appIconBytes: [String: Data] = [:]
    private var iconRefresh: Task<Void, Never>?
    private var iconSession = UUID()
    var openedBundleIDs: Set<String> = []
    var windowToBundleID: [UInt32: String] = [:]
    var windowToDockKey: [UInt32: String] = [:]
    private var primaryWindowByBundleID: [String: UInt32] = [:]
    private var lastOpenedBundleID: String?
    private var lastOpenedAtByBundleID: [String: CFAbsoluteTime] = [:]
    private var pendingActivationUntilByAppKey: [String: CFAbsoluteTime] = [:]
    private var activeDragSourceAppKey: String?
    private var earlyUnroutedVideo: [UInt32: [EncodedVideoPacket]] = [:]
    private var earlyFallbackTasks: [UInt32: Task<Void, Never>] = [:]
    private var nextCascadeSlot: Int = 0

    // Callbacks wired by AppState
    var isFullDesktopOpen: Bool {
        openedBundleIDs.contains(where: MultiWindowCaptureManager.isDesktopBundle)
    }

    /// 设备簿里这台设备当前的密钥，没验证过就是空。
    var savedKey: () -> String = { "" }
    var onStateMutated: (() -> Void)?
    var onConnected: ((_ session: RemotePeerSession, _ remoteName: String, _ remoteDeviceID: String, _ remoteKey: String) -> Void)?
    var onDisconnected: ((_ session: RemotePeerSession) -> Void)?
    var onStatusLog: ((String) -> Void)?
    var onRemoteClipboard: ((_ session: RemotePeerSession, _ hash: String, _ kind: Int32, _ text: String?, _ blobID: String?, _ mime: String?, _ imgB64: String?) -> Void)?
    var onRemoteClipboardFile: ((_ url: URL, _ blobID: String?) -> Void)?
    var onRemoteClipboardFileProgress: ((_ blobID: String, _ filename: String?, _ received: UInt64, _ total: UInt64, _ state: UInt32) -> Void)?
    var onBeforePasteShortcut: (() async -> Void)?
    private var pasteTask: Task<Void, Never>?
    private var deferredKeys: [(String, ProxyToParentControl)] = []
    var onPresentNotification: ((_ session: RemotePeerSession, _ bundleID: String, _ appName: String, _ title: String, _ subtitle: String, _ body: String, _ icon: NSImage?) -> Void)?
    var onUpdateDockBadge: ((_ dockKey: String, _ badge: String) -> Void)?

    init(
        id: String,
        sessionIndex: Int,
        alias: String,
        target: String,
        port: UInt16 = 39481,
        dockProxyManager: DockProxyManager,
        wanConfig: WanConfigModel? = nil
    ) {
        self.id = id
        self.sessionIndex = sessionIndex
        self.alias = alias
        self.target = target
        self.port = port
        self.dockProxyManager = dockProxyManager
        self.bridge = OpenUUBridge()
        if let wanConfig {
            self.bridge.setWanConfig(wanConfig)
        }
        setupBridgeCallbacks()
    }

    func dockKey(for subKey: String) -> String {
        "\(id)::\(subKey)"
    }

    private var activeDockKeys: Set<String> {
        var keys = Set(windowToDockKey.values)
        for bid in openedBundleIDs {
            keys.insert(dockKey(for: bid))
        }
        return keys
    }

    private func broadcastToSessionProxies(_ msg: ParentToProxyControl) {
        for key in activeDockKeys {
            dockProxyManager.ipcServer.sendControl(msg, to: key)
        }
    }

    private func recomputeOpenWindowCount() {
        let prefix = "\(id)::"
        var panesBySubKey: [String: OpenPaneItem] = [:]
        var count = 0
        for (winID, dockKey) in windowToDockKey {
            guard !locallyClosedWindows.contains(winID),
                  (knownWindows[winID]?.kind ?? 0) != 2 else { continue }
            count += 1
            let subKey = dockKey.hasPrefix(prefix) ? String(dockKey.dropFirst(prefix.count)) : dockKey
            if panesBySubKey[subKey] == nil {
                let isDesktop = MultiWindowCaptureManager.isDesktopWindow(winID) || subKey == "desktop"
                let bundleID = windowToBundleID[winID]
                let matchedApp = bundleID.flatMap { bid in remoteApps.first(where: { $0.bundle_id == bid }) }
                let rawTitle = knownWindows[winID]?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let appName: String
                if isDesktop {
                    appName = L10n.t("session.full_desktop")
                } else if let matchedApp {
                    appName = matchedApp.name
                } else if !rawTitle.isEmpty {
                    appName = rawTitle
                } else {
                    appName = L10n.t("device.remote_window")
                }
                let displayTitle = rawTitle.isEmpty ? appName : rawTitle
                panesBySubKey[subKey] = OpenPaneItem(
                    id: subKey,
                    appName: appName,
                    title: displayTitle,
                    bundleID: bundleID,
                    isFullDesktop: isDesktop
                )
            }
        }
        let sortedPanes = panesBySubKey.values.sorted { lhs, rhs in
            if lhs.isFullDesktop != rhs.isFullDesktop { return !lhs.isFullDesktop }
            return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
        }
        if openPanes != sortedPanes {
            openPanes = sortedPanes
        }
        if openWindowCount != count {
            openWindowCount = count
            onStateMutated?()
        }
    }

    private(set) var connectedTailIP: String?

    private func setupBridgeCallbacks() {
        bridge.onStatus = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.statusMessage = L10n.translateCoreMessage(msg)
                self.onStatusLog?("[\(self.alias)] \(L10n.translateCoreMessage(msg))")
                if msg.hasPrefix("connected to host:") {
                    let rawName = msg
                        .replacingOccurrences(of: "connected to host:", with: "")
                        .components(separatedBy: " (")
                        .first?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? self.alias
                    self.remoteHostName = rawName
                    self.connectingStartedAt = nil
                    self.phase = .connected
                    self.audioPlayer.setMuted(self.isAudioMuted)
                    self.bridge.sendAudioControl(enabled: !self.isAudioMuted, muteHost: self.muteHostSpeakers)
                    self.bridge.sendStreamQuality(
                        qualityMode: self.qualityMode.rawValue,
                        preferHEVC: self.preferHEVC,
                        hevcUnsupported: false
                    )
                    self.bridge.sendMouseInteractionMode(mode: self.singleWindowMouseMode)
                    let snapshot = self.bridge.getIdentitySnapshot()
                    self.connectedTailIP = snapshot?.active_tail_ip
                    let remoteDevID = snapshot?.active_peer_id ?? ""
                    self.iconPeerID = remoteDevID
                    self.bridge.watchAppList()
                    self.onConnected?(self, rawName, remoteDevID, snapshot?.active_peer_key ?? "")
                    if self.autoOpenFullDesktopOnConnect {
                        self.autoOpenFullDesktopOnConnect = false
                        self.openFullDesktop()
                    }
                } else if msg.hasPrefix("connect failed:") {
                    let rawReason = msg.replacingOccurrences(of: "connect failed:", with: "").trimmingCharacters(in: .whitespaces)
                    let isAuthReauthNeeded = self.lastConnectUsedEmptyPassword && rawReason.contains("设备代码不存在或访问密码错误")
                    let reason = isAuthReauthNeeded ? L10n.t("status.reauth_pin_needed") : L10n.translateCoreMessage(rawReason)
                    self.cleanupSessionWindows()
                    self.connectingStartedAt = nil
                    self.phase = .error(reason)
                    if isAuthReauthNeeded {
                        self.onReauthPinNeeded?(self)
                    }
                    self.onStateMutated?()
                } else if msg.contains("disconnected") {
                    self.cleanupSessionWindows()
                    self.connectingStartedAt = nil
                    self.phase = .idle
                    self.onDisconnected?(self)
                    self.onStateMutated?()
                } else if self.phase.isConnecting {
                    self.onStateMutated?()
                }
            }
        }

        bridge.onControlEvent = { [weak self] evt in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch evt.type {
                case "link_quality":
                    let modeRaw = evt.link_mode ?? "lan"
                    let rtt = evt.rtt_ms ?? 0
                    let tier = StreamNetworkTier(rawValue: modeRaw) ?? .lan
                    // Only WAN Relay needs the larger 75 ms jitter buffer; LAN and WAN Direct both use the 20 ms direct lead.
                    let wan = (tier == .wanRelay)
                    if self.isWanMode != wan {
                        self.isWanMode = wan
                        self.broadcastToSessionProxies(ParentToProxyControl(kind: .setWanJitterMode, boolValue: wan))
                    }
                    if let os = evt.peer_os?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       !os.isEmpty, self.remotePeerOS != os {
                        self.remotePeerOS = os
                        self.broadcastToSessionProxies(ParentToProxyControl(kind: .setRemoteHostOS, stringValue: os))
                    }
                    let newLink = SessionLink(tier: tier, transport: evt.link_transport, rtt: rtt)
                    if self.lastFocus != nil && (self.link?.tier != tier || self.link?.transport != newLink.transport) {
                        self.lastFocus = nil
                        self.sendVisibility()
                    }
                    self.link = newLink
                    self.broadcastToSessionProxies(Self.linkControl(newLink))
                    self.onStateMutated?()
                case "host_screen_power_state":
                    let snap = HostScreenPowerSnapshot(
                        supported: evt.supported ?? false,
                        allowedByHost: evt.allowed_by_host ?? false,
                        physicalLan: evt.physical_lan ?? false,
                        screenOffActive: evt.screen_off_active ?? false,
                        statusHint: evt.status_hint ?? ""
                    )
                    if self.hostScreenPower != snap {
                        self.hostScreenPower = snap
                        OpenUULogger.shared.info(
                            "PRIVACY",
                            "[\(self.alias)] host_screen_power_state supported=\(snap.supported) allowed=\(snap.allowedByHost) active=\(snap.screenOffActive) hint=\(snap.statusHint)"
                        )
                        self.broadcastToSessionProxies(
                            ParentToProxyControl(kind: .setHostScreenPower, hostScreenPower: snap)
                        )
                        self.onStateMutated?()
                    }
                case "display_preview":
                    guard self.phase.isConnected else { return }
                    self.displayPreviews.receive(evt, displays: self.remoteDisplays, locked: self.hostLockState.isLockedOrFailing)
                case "host_lock_state":
                    let snap = HostLockStateSnapshot(
                        phase: Int(evt.phase ?? 0),
                        autoUnlockAvailable: evt.auto_unlock_available ?? false,
                        statusHint: evt.status_hint ?? ""
                    )
                    if self.hostLockState != snap {
                        if snap.isLockedOrFailing != self.hostLockState.isLockedOrFailing {
                            self.displayPreviews.clearImages()
                        }
                        self.hostLockState = snap
                        OpenUULogger.shared.info(
                            "UNLOCK",
                            "[\(self.alias)] host_lock_state phase=\(snap.phase) avail=\(snap.autoUnlockAvailable) hint=\(snap.statusHint)"
                        )
                        self.broadcastToSessionProxies(
                            ParentToProxyControl(kind: .setHostLockState, hostLockState: snap)
                        )
                        self.onStateMutated?()
                    }
                case "cursor":
                    if let kind = evt.kind {
                        self.broadcastToSessionProxies(ParentToProxyControl(kind: .cursorUpdate, cursorKind: kind))
                    }
                case "window_topology":
                    if let windows = evt.windows {
                        let summary = windows.map { "\($0.window_id)(k\($0.kind),\(Int($0.width))x\(Int($0.height)))" }.joined(separator: ",")
                        OpenUULogger.shared.debug("TOPO", "[\(self.alias)] window_topology count=\(windows.count) [\(summary)]")
                        self.reconcileRemoteWindows(windows)
                    }
                case "list_apps_resp":
                    if let apps = evt.apps {
                        self.refreshAppIcons(apps)
                        self.remoteApps = apps
                        self.updateRunningApps(from: apps)
                        self.syncRemoteDisplays(from: apps)
                        self.onStateMutated?()
                    }
                case "clipboard_sync":
                    self.onRemoteClipboard?(
                        self,
                        evt.content_hash ?? "",
                        evt.clip_kind ?? 0,
                        evt.text,
                        evt.blob_id,
                        evt.mime_type,
                        evt.image_b64
                    )
                case "notification":
                    let bid = evt.app_bundle_id ?? ""
                    let appName = self.remoteApps.first(where: { $0.bundle_id == bid })?.name ?? bid
                    let icon = self.compositedIcons[bid]
                    self.onPresentNotification?(
                        self,
                        bid,
                        "\(appName) · \(self.alias)",
                        evt.title ?? "",
                        evt.subtitle ?? "",
                        evt.body ?? "",
                        icon
                    )
                case "badge_update":
                    let bid = evt.app_bundle_id ?? ""
                    let badge = evt.badge_text ?? ""
                    if !bid.isEmpty {
                        self.onUpdateDockBadge?(self.dockKey(for: bid), badge)
                    }
                case "file_transfer_progress":
                    let winID = evt.window_id ?? 0
                    let blobID = evt.blob_id ?? ""
                    let name = evt.filename ?? "file.bin"
                    let received = evt.received_bytes ?? 0
                    let total = evt.total_bytes ?? 0
                    let state = evt.transfer_state ?? 0
                    if winID == 0, !blobID.isEmpty {
                        self.onRemoteClipboardFileProgress?(blobID, name, received, total, state)
                    } else if winID == 0xFFFF_FFFE, !blobID.isEmpty,
                       let targetKey = self.activeDragSourceAppKey ?? self.windowToDockKey.values.first {
                        if state == 1 {
                            self.dockProxyManager.ipcServer.sendControl(
                                ParentToProxyControl(
                                    kind: .dragOutStarted,
                                    blobID: blobID,
                                    filename: name,
                                    totalBytes: total
                                ),
                                to: targetKey
                            )
                        } else if state == 2 {
                            self.dockProxyManager.ipcServer.sendControl(
                                ParentToProxyControl(
                                    kind: .dragOutProgress,
                                    blobID: blobID,
                                    filename: name,
                                    receivedBytes: received,
                                    totalBytes: total
                                ),
                                to: targetKey
                            )
                        } else if state == 3 {
                            self.dockProxyManager.ipcServer.sendControl(
                                ParentToProxyControl(kind: .dragOutFailed, blobID: blobID),
                                to: targetKey
                            )
                        }
                    }
                case "file_drop":
                    if let path = evt.local_path, !path.isEmpty {
                        let url = URL(fileURLWithPath: path)
                        let winID = evt.window_id ?? 0
                        let blobID = evt.blob_id ?? ""
                        let total = evt.total_bytes ?? 0
                        if winID == 0xFFFF_FFFE {
                            if let targetKey = self.activeDragSourceAppKey ?? self.windowToDockKey.values.first {
                                self.dockProxyManager.ipcServer.sendControl(
                                    ParentToProxyControl(
                                        kind: .dragOutCompleted,
                                        blobID: blobID,
                                        filePath: path,
                                        totalBytes: total
                                    ),
                                    to: targetKey
                                )
                            } else {
                                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                            }
                        } else {
                            self.onRemoteClipboardFile?(url, blobID.isEmpty ? nil : blobID)
                        }
                    }
                default:
                    break
                }
            }
        }

        let ipc = dockProxyManager.ipcServer
        let sid = self.id
        bridge.onVideoFrame = { [weak self] packet in
            // Lock-only direct forwarding onto the child proxy's Unix socket (zero `@MainActor` hop at 60fps).
            if ipc.forwardVideoPacketFast(sessionID: sid, packet: packet) {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleUnroutedVideoPacket(packet)
            }
        }

        let player = audioPlayer
        bridge.onAudioFrame = { packet in
            player.enqueue(packet)
        }
    }

    // MARK: - Child Proxy IPC Lifecycle & Input Forwarding

    /// 链路信息原样传给代理进程，由代理自己按当前语言拼文案。
    private static func linkControl(_ link: SessionLink) -> ParentToProxyControl {
        ParentToProxyControl(
            kind: .setLinkMode,
            uint32Value: link.rtt,
            stringValue: link.tier.rawValue,
            linkTransport: link.transport
        )
    }

    func handleProxyConnected(appKey: String) {
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(
                kind: .syncInitialState,
                boolValue: showDebugHUD,
                uint32Value: qualityMode.rawValue,
                secondBoolValue: isAudioMuted,
                thirdBoolValue: isWanMode,
                mouseMode: singleWindowMouseMode.rawValue
            ),
            to: appKey
        )
        if !remotePeerOS.isEmpty {
            dockProxyManager.ipcServer.sendControl(
                ParentToProxyControl(kind: .setRemoteHostOS, stringValue: remotePeerOS),
                to: appKey
            )
        }
        if let link {
            dockProxyManager.ipcServer.sendControl(Self.linkControl(link), to: appKey)
        }
        if hostScreenPower.supported {
            dockProxyManager.ipcServer.sendControl(
                ParentToProxyControl(kind: .setHostScreenPower, hostScreenPower: hostScreenPower),
                to: appKey
            )
        }
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(kind: .setHostLockState, hostLockState: hostLockState),
            to: appKey
        )
        for (winID, boundKey) in windowToDockKey where boundKey == appKey && !locallyClosedWindows.contains(winID) {
            if let item = knownWindows[winID] {
                sendTopologySpec(for: item, to: appKey)
            }
        }
        if let until = pendingActivationUntilByAppKey[appKey], CFAbsoluteTimeGetCurrent() <= until {
            let hasHostedWindow = windowToDockKey.values.contains(appKey)
            if hasHostedWindow {
                pendingActivationUntilByAppKey.removeValue(forKey: appKey)
            }
            if dockProxyManager.isOpenUUOrProxyFrontmost(forSessionPrefix: "\(id)::") {
                dockProxyManager.activateAndFocus(appKey: appKey, retryUntilFrontmost: true)
            }
        }
    }

    private var visibility = RemoteWindowVisibility()
    private var lastFocus: RemoteWindowVisibility?

    private func sendVisibility() {
        guard lastFocus != visibility else { return }
        if bridge.sendFocusWindow(windowID: visibility.focusedID, occludedWindowIDs: visibility.occluded.sorted(), hasVisibilityState: true) {
            lastFocus = visibility
        }
    }

    func handleProxyControlMessage(appKey: String, msg: ProxyToParentControl) {
        if pasteTask != nil && (msg.kind == .key || msg.kind == .textCommit || msg.kind == .beforePasteShortcut) {
            deferredKeys.append((appKey, msg))
            return
        }
        switch msg.kind {
        case .windowFocusState:
            guard let id = msg.windowID, windowToDockKey[id] == appKey else { return }
            visibility.update(id: id, focused: msg.boolValue == true, hidden: msg.secondBoolValue == true, closed: msg.windowClosed == true)
            if lastFocus != visibility { objectWillChange.send() }
            sendVisibility()
        case .mouse:
            guard let winID = msg.windowID, let mType = msg.mouseType else { return }
            if mType == 1 {
                activeDragSourceAppKey = appKey
            }
            bridge.sendMouse(
                windowID: winID,
                x: msg.x ?? 0,
                y: msg.y ?? 0,
                type: mType,
                button: msg.button ?? 0,
                clickCount: msg.clickCount ?? 1,
                modifiers: msg.modifiers ?? 0
            )

        case .scroll:
            guard let winID = msg.windowID else { return }
            bridge.sendScroll(
                windowID: winID,
                x: msg.x ?? 0,
                y: msg.y ?? 0,
                deltaX: msg.deltaX ?? 0,
                deltaY: msg.deltaY ?? 0,
                isContinuous: msg.isContinuous ?? true,
                modifiers: msg.modifiers ?? 0
            )

        case .key:
            guard let winID = msg.windowID, let keyCode = msg.keyCode else { return }
            bridge.sendKey(
                windowID: winID,
                keyCode: keyCode,
                isDown: msg.isDown ?? false,
                isRepeat: msg.isRepeat ?? false,
                modifiers: msg.modifiers ?? 0
            )

        case .textCommit:
            guard let winID = msg.windowID, let text = msg.text, !text.isEmpty else { return }
            bridge.sendTextCommit(windowID: winID, text: text)

        case .resizeWindow:
            guard let winID = msg.windowID, let w = msg.width, let h = msg.height else { return }
            bridge.sendResizeWindow(windowID: winID, width: w, height: h)

        case .fileDrop:
            guard let winID = msg.windowID, let paths = msg.filePaths else { return }
            let rx = msg.x ?? 0
            let ry = msg.y ?? 0
            for path in paths {
                bridge.sendFileBlob(windowID: winID, x: rx, y: ry, fileURL: URL(fileURLWithPath: path))
            }

        case .beforePasteShortcut:
            pasteTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await onBeforePasteShortcut?()
                guard !Task.isCancelled else { return }
                pasteTask = nil
                let keys = deferredKeys
                deferredKeys.removeAll()
                guard phase.isConnected else { return }
                for (key, message) in keys { handleProxyControlMessage(appKey: key, msg: message) }
            }

        case .toggleAudioMute:
            isAudioMuted.toggle()

        case .setQualityMode:
            if let raw = msg.qualityMode, let mode = StreamQualityMode(rawValue: raw) {
                applyStreamQuality(mode: mode, preferHEVC: preferHEVC)
            }

        case .setMouseMode:
            if let raw = msg.mouseMode, let mode = SingleWindowMouseMode(rawValue: raw) {
                applySingleWindowMouseMode(mode)
            }

        case .setHostScreenOff:
            if let targetOff = msg.boolValue {
                setHostScreenOff(targetOff)
            }
        case .requestHostUnlock:
            bridge.sendHostUnlockRequest()
        case .openFullDesktop:
            openFullDesktop()

        case .selectHostDisplay:
            let display = msg.windowID ?? MultiWindowCaptureManager.fullDesktopWindowID
            if supportsMultiDisplay {
                openDisplay(display)
                // The window's own menu already ticked the other display, put its real one back.
                pushDisplaysToDesktopProxies()
            } else {
                selectFullDesktopDisplay(display)
            }

        case .requestKeyframe:
            if let winID = msg.windowID, winID != 0, !locallyClosedWindows.contains(winID) {
                bridge.requestKeyframe(windowID: winID)
            }

        case .cancelIncomingBlob:
            if let blobID = msg.blobID, !blobID.isEmpty {
                OpenUUBridge.cancelIncomingBlob(blobID: blobID)
            }

        case .debugLog:
            if let text = msg.text, !text.isEmpty {
                onStatusLog?("[\(alias)] \(text)")
            }

        case .windowClosedByUser:
            guard let closedID = msg.windowID else { return }
            latestVideoTelemetryByWindow.removeValue(forKey: closedID)
            handleWindowClosedByUser(closedID: closedID)

        case .videoTelemetry:
            if let winID = msg.windowID, let snap = msg.telemetry {
                latestVideoTelemetryByWindow[winID] = snap
            }

        case .firstWindowShown:
            let hasPending = (pendingActivationUntilByAppKey[appKey] ?? 0) >= CFAbsoluteTimeGetCurrent()
            if hasPending || dockProxyManager.isOpenUUOrProxyFrontmost(forSessionPrefix: "\(id)::") {
                pendingActivationUntilByAppKey.removeValue(forKey: appKey)
                dockProxyManager.activateAndFocus(
                    appKey: appKey,
                    windowID: msg.windowID,
                    retryUntilFrontmost: hasPending
                )
            }

        default:
            break
        }
    }

    private func handleWindowClosedByUser(closedID: UInt32) {
        locallyClosedWindows.insert(closedID)
        unbindWindow(closedID, sendCloseToChild: false)
        dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(closedID)"))

        let childIDs = knownWindows.values
            .filter { $0.parent_window_id == closedID }
            .map(\.window_id)
        for childID in childIDs {
            locallyClosedWindows.insert(childID)
            windowToBundleID.removeValue(forKey: childID)
            unbindWindow(childID, sendCloseToChild: true)
            dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(childID)"))
        }

        bridge.stopRemoteSession(windowID: closedID)
        if let bid = windowToBundleID.removeValue(forKey: closedID) {
            if primaryWindowByBundleID[bid] == closedID {
                primaryWindowByBundleID.removeValue(forKey: bid)
            }
            let bidStillHasOpenWindows = windowToBundleID.contains { (wid, mappedBid) in
                mappedBid == bid && !locallyClosedWindows.contains(wid)
            }
            if !bidStillHasOpenWindows {
                primaryWindowByBundleID.removeValue(forKey: bid)
                openedBundleIDs.remove(bid)
                dockProxyManager.removeDockIcon(for: dockKey(for: bid))
            }
        }
        if MultiWindowCaptureManager.isDesktopWindow(closedID) {
            let desktopBid = MultiWindowCaptureManager.desktopBundleID(for: closedID)
            openedBundleIDs.remove(desktopBid)
            dockProxyManager.removeDockIcon(for: dockKey(for: desktopBid))
        }
        recomputeOpenWindowCount()
    }

    private func handleUnroutedVideoPacket(_ packet: EncodedVideoPacket) {
        let winID = packet.windowID
        guard !locallyClosedWindows.contains(winID) else { return }

        if let existingKey = windowToDockKey[winID] {
            dockProxyManager.ipcServer.sendVideoPacket(packet, to: existingKey, sessionID: id)
            return
        }

        if MultiWindowCaptureManager.isDesktopWindow(winID) {
            let desktopBid = MultiWindowCaptureManager.desktopBundleID(for: winID)
            // 关窗后还会收到路上的旧画面，不能凭它把窗口再打开。
            guard openedBundleIDs.contains(desktopBid) else { return }
            let desktopKey = dockKey(for: desktopBid)
            let desktopTitle = remoteApps.first(where: { $0.bundle_id == MultiWindowCaptureManager.fullDesktopBundleID })?.name
                ?? L10n.f("device.full_desktop_short", alias)
            let icon = fullDesktopIcon()
            windowToBundleID[winID] = desktopBid
            dockProxyManager.ensureDockIcon(for: desktopKey, title: desktopTitle, compositedIcon: icon)
            bindWindow(winID, to: desktopKey)
            dockProxyManager.ipcServer.sendVideoPacket(packet, to: desktopKey, sessionID: id)
            recomputeOpenWindowCount()
            return
        }

        // Hold early packets briefly (~0–150ms) until `window_topology` announces exact window kind/title/icon.
        let isKeyframe = (packet.flags & 1) != 0
        var list = earlyUnroutedVideo[winID] ?? []
        if isKeyframe {
            list.removeAll(keepingCapacity: true)
        }
        if list.count < 60 {
            list.append(packet)
        }
        earlyUnroutedVideo[winID] = list

        if earlyFallbackTasks[winID] == nil {
            earlyFallbackTasks[winID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, !Task.isCancelled else { return }
                self.earlyFallbackTasks.removeValue(forKey: winID)
                guard !self.locallyClosedWindows.contains(winID),
                      !self.openedBundleIDs.isEmpty,
                      self.windowToDockKey[winID] == nil,
                      self.windowToDockKey.isEmpty,
                      let queued = self.earlyUnroutedVideo.removeValue(forKey: winID),
                      !queued.isEmpty else {
                    return
                }
                let fallbackBid = self.lastOpenedBundleID
                    ?? self.openedBundleIDs.first
                    ?? "remote"
                let appKey = self.dockKey(for: fallbackBid)
                let appTitle = self.remoteApps.first(where: { $0.bundle_id == fallbackBid })?.name ?? L10n.t("device.remote_window")
                let icon = self.compositedIcons[fallbackBid] ?? IconCompositor.compositeWithOpenUUBadge(nil)
                self.dockProxyManager.ensureDockIcon(for: appKey, title: appTitle, compositedIcon: icon)
                self.windowToBundleID[winID] = fallbackBid
                self.bindWindow(winID, to: appKey)
                for pkt in queued {
                    self.dockProxyManager.ipcServer.sendVideoPacket(pkt, to: appKey, sessionID: self.id)
                }
                self.recomputeOpenWindowCount()
            }
        }
    }

    private func bindWindow(_ windowID: UInt32, to appKey: String) {
        if let prevKey = windowToDockKey[windowID], prevKey != appKey {
            dockProxyManager.ipcServer.sendControl(
                ParentToProxyControl(kind: .closeWindow, windowID: windowID),
                to: prevKey
            )
            dockProxyManager.noteWindowUnbound(windowID: windowID, from: prevKey)
        }
        windowToDockKey[windowID] = appKey
        dockProxyManager.noteWindowBound(windowID: windowID, to: appKey)
        dockProxyManager.ipcServer.bindWindowRoute(sessionID: id, windowID: windowID, to: appKey)
    }

    private func unbindWindow(_ windowID: UInt32, sendCloseToChild: Bool) {
        if visibility.focusedID == windowID || visibility.occluded.contains(windowID) {
            visibility.update(id: windowID, focused: false, hidden: false, closed: true)
            sendVisibility()
        }
        earlyFallbackTasks.removeValue(forKey: windowID)?.cancel()
        earlyUnroutedVideo.removeValue(forKey: windowID)
        dockProxyManager.ipcServer.unbindWindowRoute(sessionID: id, windowID: windowID)
        if let appKey = windowToDockKey.removeValue(forKey: windowID) {
            dockProxyManager.noteWindowUnbound(windowID: windowID, from: appKey)
            if sendCloseToChild {
                dockProxyManager.ipcServer.sendControl(
                    ParentToProxyControl(kind: .closeWindow, windowID: windowID),
                    to: appKey
                )
            }
        }
    }

    // MARK: - Session Connection & App Launch API

    /// `asTyped` 用于用户刚手动输入的目标：输什么就连什么，不按设备簿里的密钥找。
    func connect(password: String, autoOpenDesktop: Bool = false, asTyped: Bool = false) {
        displayPreviews = DisplayPreviews()
        resetAppIcons()
        autoOpenFullDesktopOnConnect = autoOpenDesktop
        lastConnectUsedEmptyPassword = password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        connectingStartedAt = Date()
        phase = .connecting
        link = nil
        statusMessage = L10n.f("status.connecting_target", DeviceCodeFormatter.formatInput(target))
        onStateMutated?()
        _ = bridge.connectDevice(key: asTyped ? "" : savedKey(), savedTarget: target, defaultPort: port, pin: password)
    }

    func disconnect() {
        bridge.disconnect()
        cleanupSessionWindows()
        connectingStartedAt = nil
        phase = .idle
        onStatusLog?(L10n.f("log.session_disconnected", alias))
    }

    func refreshLocalizedStrings() {
        objectWillChange.send()
        if case .idle = phase {
            statusMessage = L10n.t("status.disconnected")
        }
        broadcastToSessionProxies(ParentToProxyControl(kind: .setLanguage, stringValue: AppLanguageManager.shared.selection.rawValue))
    }

    func clearError() {
        if case .error = phase {
            phase = .idle
            onStateMutated?()
        }
    }

    func elapsedConnectingSeconds(at now: Date = Date()) -> Int {
        guard let start = connectingStartedAt else { return 0 }
        return max(0, Int(now.timeIntervalSince(start)))
    }

    func refreshApps() {
        bridge.requestAppList()
    }

    private func resetAppIcons() {
        iconSession = UUID()
        iconRefresh = nil
        iconPeerID = ""
        appIconBytes.removeAll()
        compositedIcons.removeAll()
        remoteApps = []
        runningApps = []
        justOpenedApps = []
        lostDisplay = nil
    }

    private func canCacheIcon(_ bundle: String) -> Bool {
        !bundle.isEmpty && !MultiWindowCaptureManager.isDesktopBundle(bundle)
            && !bundle.localizedCaseInsensitiveContains("AppEx")
    }

    private func setAppIcon(_ image: NSImage, for bundle: String) {
        let icon = IconCompositor.compositeWithOpenUUBadge(image)
        compositedIcons[bundle] = icon
        // A secondary window can own its own proxy even after the primary closes.
        let primary = primaryWindowByBundleID[bundle].flatMap { knownWindows[$0] }
        if openedBundleIDs.contains(bundle), (primary?.icon_png_b64 ?? "").isEmpty {
            dockProxyManager.updateIcon(icon, for: dockKey(for: bundle))
        }
        for (window, key) in windowToDockKey where windowToBundleID[window] == bundle {
            guard key == dockKey(for: "win-\(window)"), let item = knownWindows[window],
                  item.kind != 2, (item.icon_png_b64 ?? "").isEmpty else { continue }
            dockProxyManager.updateIcon(icon, for: key)
        }
    }

    private func refreshAppIcons(_ apps: [RemoteAppSummary]) {
        // Compare each batch with the last applied one, including same-size replacements.
        iconRefresh = Task { [weak self, previous = iconRefresh, session = iconSession] in
            await previous?.value
            guard let self, self.iconSession == session else { return }
            await self.applyAppIcons(apps, session: session)
        }
    }

    private func applyAppIcons(_ apps: [RemoteAppSummary], session: UUID) async {
        if iconPeerID.isEmpty {
            iconPeerID = bridge.getIdentitySnapshot()?.active_peer_id ?? ""
        }
        let peer = iconPeerID
        var received: [String: Data] = [:]
        var missing: Set<String> = []
        var selected: [String: Data] = [:]
        var placeholders = Set<String>()
        for app in apps {
            let bundle = app.bundle_id
            let persist = !peer.isEmpty && canCacheIcon(bundle)
            if let text = app.icon_png_b64, !text.isEmpty, let png = Data(base64Encoded: text) {
                let current = received[bundle] ?? selected[bundle] ?? appIconBytes[bundle]
                if RemoteIconCache.preferred(png, over: current) == current { continue }
                if NSImage(data: png) != nil {
                    if persist {
                        received[bundle] = png
                    } else {
                        selected[bundle] = png
                    }
                    continue
                }
            }
            guard appIconBytes[bundle] == nil, received[bundle] == nil, selected[bundle] == nil else { continue }
            if persist { missing.insert(bundle) }
            if compositedIcons[bundle] == nil { placeholders.insert(bundle) }
        }
        if !received.isEmpty || !missing.isEmpty {
            let resolved = await RemoteIconCache.shared.refresh(peer: peer, received: received, missing: missing)
            guard iconSession == session, iconPeerID == peer else { return }
            selected.merge(resolved) { _, latest in latest }
            // Early video can install the local desktop symbol while other icons load from disk.
            let desktop = MultiWindowCaptureManager.fullDesktopBundleID
            if let png = selected[desktop], RemoteIconCache.preferred(png, over: appIconBytes[desktop]) != png {
                selected.removeValue(forKey: desktop)
            }
        }
        guard !selected.isEmpty || !placeholders.isEmpty else { return }
        objectWillChange.send()
        for (bundle, png) in selected {
            guard let image = NSImage(data: png) else { continue }
            appIconBytes[bundle] = png
            setAppIcon(image, for: bundle)
        }
        for bundle in placeholders where compositedIcons[bundle] == nil {
            compositedIcons[bundle] = IconCompositor.compositeWithOpenUUBadge(nil)
        }
        onStateMutated?()
    }

    private func recordIconUse(_ bundle: String) {
        guard !iconPeerID.isEmpty, canCacheIcon(bundle) else { return }
        Task { [peer = iconPeerID, png = appIconBytes[bundle]] in
            await RemoteIconCache.shared.recordUse(peer: peer, bundle: bundle, png: png)
        }
    }

    func findRemoteApp(bundleID: String) -> RemoteAppSummary? {
        if let exact = remoteApps.first(where: { $0.bundle_id == bundleID }) {
            return exact
        }
        return remoteApps.first(where: { $0.bundle_id.caseInsensitiveCompare(bundleID) == .orderedSame })
    }

    func openAppByBundleID(_ bundleID: String, fallbackName: String = "", fromNotification: Bool = false) {
        if let index = MultiWindowCaptureManager.extraDesktopIndex(ofBundle: bundleID) {
            openDisplay(MultiWindowCaptureManager.fullDesktopWindowID + UInt32(index))
            return
        }
        if let existing = findRemoteApp(bundleID: bundleID) {
            openApp(existing, fromNotification: fromNotification)
            return
        }
        let cleanTitle = fallbackName
            .replacingOccurrences(of: " · \(alias)", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = RemoteAppSummary(
            bundle_id: bundleID,
            name: cleanTitle.isEmpty ? bundleID : cleanTitle,
            pid: 0,
            window_count: 1,
            icon_png_b64: nil
        )
        openApp(fallback, fromNotification: fromNotification)
        refreshApps()
    }

    func openApp(_ app: RemoteAppSummary, fromNotification: Bool = false) {
        recordIconUse(app.bundle_id)
        locallyClosedWindows.removeAll()
        openedBundleIDs.insert(app.bundle_id)
        lastOpenedBundleID = app.bundle_id
        lastOpenedAtByBundleID[app.bundle_id] = CFAbsoluteTimeGetCurrent()
        let icon = compositedIcons[app.bundle_id] ?? IconCompositor.compositeWithOpenUUBadge(
            IconCompositor.decodeBase64PNG(app.icon_png_b64 ?? "")
        )
        compositedIcons[app.bundle_id] = icon

        launchProxy(bundleID: app.bundle_id, title: app.name, icon: icon, activationGrace: fromNotification ? 5.0 : 3.5)
        let appKey = dockKey(for: app.bundle_id)
        let startWindowID: UInt32
        if app.bundle_id == MultiWindowCaptureManager.fullDesktopBundleID {
            startWindowID = remoteDisplays.isEmpty
                ? loadRememberedDisplayWindowID()
                : resolvePreferredFullDesktopDisplayWindowID()
            activeDisplayWindowID = startWindowID
            pushDisplaysToDesktopProxies()
        } else {
            startWindowID = 0
        }
        dockProxyManager.activateAndFocus(appKey: appKey, retryUntilFrontmost: true)
        bridge.startRemoteSession(bundleID: app.bundle_id, windowID: startWindowID)
        onStatusLog?(L10n.f("log.session_opening_app", alias, app.name))
        objectWillChange.send()
    }

    private func launchProxy(bundleID: String, title: String, icon: NSImage, activationGrace: CFAbsoluteTime = 3.5) {
        let appKey = dockKey(for: bundleID)
        pendingActivationUntilByAppKey[appKey] = CFAbsoluteTimeGetCurrent() + activationGrace
        dockProxyManager.ensureDockIcon(for: appKey, title: title, compositedIcon: icon)
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(
                kind: .syncInitialState,
                boolValue: showDebugHUD,
                uint32Value: qualityMode.rawValue,
                stringValue: "clear_suppressed",
                secondBoolValue: isAudioMuted,
                thirdBoolValue: isWanMode,
                mouseMode: singleWindowMouseMode.rawValue
            ),
            to: appKey
        )
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(kind: .setHostLockState, hostLockState: hostLockState),
            to: appKey
        )
    }

    // MARK: - Remote displays

    /// The window that shows `display` right now, or nil. Displays are named by their selector ID in the app list.
    func desktopWindow(showing display: UInt32) -> UInt32? {
        let main = MultiWindowCaptureManager.fullDesktopWindowID
        if activeDisplayWindowID == display, openedBundleIDs.contains(MultiWindowCaptureManager.fullDesktopBundleID) {
            return main
        }
        guard display >= main else { return nil }
        let extra = MultiWindowCaptureManager.extraDesktopWindowID(displayIndex: Int(display - main))
        return openedBundleIDs.contains(MultiWindowCaptureManager.desktopBundleID(for: extra)) ? extra : nil
    }

    /// On slower links the remote side lowers the frame rate of a display that is not the one in use.
    func isDisplayThrottled(_ display: UInt32) -> Bool {
        guard let window = desktopWindow(showing: display), let link, link.tier != .lan else { return false }
        return visibility.focusedID != 0 && visibility.focusedID != window && !visibility.occluded.contains(window)
    }

    func openDisplay(_ display: UInt32) {
        guard phase.isConnected else { return }
        let main = MultiWindowCaptureManager.fullDesktopWindowID
        if let window = desktopWindow(showing: display) {
            dockProxyManager.activateAndFocus(
                appKey: dockKey(for: MultiWindowCaptureManager.desktopBundleID(for: window)),
                windowID: window
            )
            return
        }
        lostDisplay = nil
        guard openedBundleIDs.contains(MultiWindowCaptureManager.fullDesktopBundleID) else {
            saveRememberedDisplayWindowID(display)
            openFullDesktop()
            return
        }
        guard supportsMultiDisplay, display >= main else {
            selectFullDesktopDisplay(display)
            dockProxyManager.activateAndFocus(appKey: dockKey(for: MultiWindowCaptureManager.fullDesktopBundleID), windowID: main)
            return
        }
        let window = MultiWindowCaptureManager.extraDesktopWindowID(displayIndex: Int(display - main))
        let bundleID = MultiWindowCaptureManager.desktopBundleID(for: window)
        let title = remoteDisplays.first(where: { $0.windowID == display })?.title ?? L10n.t("session.full_desktop")
        locallyClosedWindows.remove(window)
        openedBundleIDs.insert(bundleID)
        lastOpenedAtByBundleID[bundleID] = CFAbsoluteTimeGetCurrent()
        compositedIcons[bundleID] = fullDesktopIcon()
        launchProxy(bundleID: bundleID, title: title, icon: fullDesktopIcon())
        pushDisplaysToDesktopProxies()
        dockProxyManager.activateAndFocus(appKey: dockKey(for: bundleID), retryUntilFrontmost: true)
        bridge.startRemoteSession(bundleID: MultiWindowCaptureManager.fullDesktopBundleID, windowID: window)
        onStatusLog?(L10n.f("log.session_opening_app", alias, title))
        objectWillChange.send()
    }

    func closeDisplay(_ display: UInt32) {
        guard let window = desktopWindow(showing: display) else { return }
        let wasBound = windowToDockKey[window] != nil
        closeWindows(subKey: MultiWindowCaptureManager.desktopBundleID(for: window))
        // A window that is still opening has nothing bound yet, but the remote side may already be capturing.
        if !wasBound { bridge.stopRemoteSession(windowID: window) }
        locallyClosedWindows.insert(window)
        objectWillChange.send()
    }

    /// Unplugging the only display being watched should not leave the user with nothing on screen.
    private func openPrimaryIfDisplayLost() {
        guard let lost = lostDisplay, let first = remoteDisplays.first else { return }
        guard CFAbsoluteTimeGetCurrent() - lost.at < 10, !isFullDesktopOpen else {
            lostDisplay = nil
            return
        }
        if lost.index >= remoteDisplays.count { openDisplay(first.windowID) }
    }

    /// Keeps cards where they are: known apps stay put, new ones go to the end.
    private func updateRunningApps(from apps: [RemoteAppSummary]) {
        let running = apps.filter {
            !$0.is_installed_only && !MultiWindowCaptureManager.isDesktopBundle($0.bundle_id)
                && !HostAppLibraryCatalog.isSystemUI(bundleID: $0.bundle_id, name: $0.name)
        }
        let merged = Self.stableOrder(running, after: runningApps)
        if !runningApps.isEmpty {
            let known = Set(runningApps.map(\.id))
            let added = Set(merged.map(\.id)).subtracting(known)
            if !added.isEmpty {
                justOpenedApps.formUnion(added)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    self?.justOpenedApps.subtract(added)
                }
            }
        }
        runningApps = merged
    }

    nonisolated static func stableOrder(_ apps: [RemoteAppSummary], after previous: [RemoteAppSummary]) -> [RemoteAppSummary] {
        var remaining = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = previous.compactMap { remaining.removeValue(forKey: $0.id) }
        return kept + apps.compactMap { remaining.removeValue(forKey: $0.id) }
    }

    private var savedDisplayDefaultsKey: String {
        "openuu.lastDisplay.\(id)"
    }

    private func loadRememberedDisplayWindowID() -> UInt32 {
        let raw = UserDefaults.standard.integer(forKey: savedDisplayDefaultsKey)
        if raw >= Int(MultiWindowCaptureManager.fullDesktopWindowID) &&
           raw < Int(MultiWindowCaptureManager.fullDesktopWindowID) + MultiWindowCaptureManager.maxFullDesktopDisplays {
            return UInt32(raw)
        }
        return MultiWindowCaptureManager.fullDesktopWindowID
    }

    private func saveRememberedDisplayWindowID(_ windowID: UInt32) {
        UserDefaults.standard.set(Int(windowID), forKey: savedDisplayDefaultsKey)
    }

    private func resolvePreferredFullDesktopDisplayWindowID() -> UInt32 {
        let remembered = loadRememberedDisplayWindowID()
        if remoteDisplays.contains(where: { $0.windowID == remembered }) {
            return remembered
        }
        return remoteDisplays.first?.windowID ?? MultiWindowCaptureManager.fullDesktopWindowID
    }

    private func syncRemoteDisplays(from apps: [RemoteAppSummary]) {
        let desktopApp = apps.first(where: { $0.bundle_id == MultiWindowCaptureManager.fullDesktopBundleID })
        let displays: [HostDisplayOptionSnapshot] = (desktopApp?.windows ?? []).map { w in
            HostDisplayOptionSnapshot(windowID: w.window_id, title: w.title, locationHint: w.location_hint)
        }
        if remoteDisplays != displays {
            displayPreviews.clearImages()
            remoteDisplays = displays
        }
        if phase.isConnected, !displays.isEmpty, let id = displayPreviews.subscribe() {
            bridge.subscribeDisplayPreviews(id)
        }
        supportsMultiDisplay = desktopApp?.multi_display ?? false
        if displays.count >= 2 {
            if let topoDesk = knownWindows[MultiWindowCaptureManager.fullDesktopWindowID],
               let matchedByTopo = remoteDisplay(inDesktopTitle: topoDesk.title) {
                activeDisplayWindowID = matchedByTopo.windowID
            } else if !displays.contains(where: { $0.windowID == activeDisplayWindowID }) {
                activeDisplayWindowID = resolvePreferredFullDesktopDisplayWindowID()
            }
        } else {
            activeDisplayWindowID = MultiWindowCaptureManager.fullDesktopWindowID
        }
        pushDisplaysToDesktopProxies()
        openPrimaryIfDisplayLost()
    }

    /// Two identical monitors share a title, so the display already selected wins.
    private func remoteDisplay(inDesktopTitle title: String) -> HostDisplayOptionSnapshot? {
        let matches = remoteDisplays.filter { !$0.title.isEmpty && title.contains($0.title) }
        return matches.first(where: { $0.windowID == activeDisplayWindowID }) ?? matches.first
    }

    private func pushDisplaysToDesktopProxies() {
        for bundleID in openedBundleIDs where MultiWindowCaptureManager.isDesktopBundle(bundleID) {
            let selected = MultiWindowCaptureManager.extraDesktopIndex(ofBundle: bundleID)
                .map { MultiWindowCaptureManager.fullDesktopWindowID + UInt32($0) } ?? activeDisplayWindowID
            dockProxyManager.ipcServer.sendControl(
                ParentToProxyControl(
                    kind: .setHostDisplays,
                    hostDisplays: remoteDisplays,
                    selectedDisplayWindowID: selected
                ),
                to: dockKey(for: bundleID)
            )
        }
    }

    func selectFullDesktopDisplay(_ displayWindowID: UInt32) {
        guard phase.isConnected else { return }
        let targetID: UInt32 = remoteDisplays.contains(where: { $0.windowID == displayWindowID })
            ? displayWindowID
            : (remoteDisplays.first?.windowID ?? MultiWindowCaptureManager.fullDesktopWindowID)
        activeDisplayWindowID = targetID
        saveRememberedDisplayWindowID(targetID)
        pushDisplaysToDesktopProxies()
        bridge.startRemoteSession(bundleID: MultiWindowCaptureManager.fullDesktopBundleID, windowID: targetID)
    }

    func setHostScreenOff(_ targetOff: Bool) {
        guard phase.isConnected else { return }
        OpenUULogger.shared.info("PRIVACY", "[\(alias)] sending host_screen_power_req screen_off=\(targetOff)")
        bridge.sendHostScreenPowerRequest(screenOff: targetOff)
    }

    @discardableResult
    private func fullDesktopIcon() -> NSImage {
        let bundle = MultiWindowCaptureManager.fullDesktopBundleID
        if let icon = compositedIcons[bundle] { return icon }
        let symbol = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: L10n.t("device.full_desktop_a11y"))
        let encoded = IconCompositor.encodeIconToBase64PNG(symbol, size: 128)
        if !encoded.isEmpty {
            appIconBytes[bundle] = Data(base64Encoded: encoded)
        }
        let icon = IconCompositor.compositeWithOpenUUBadge(symbol)
        compositedIcons[bundle] = icon
        return icon
    }

    func openFullDesktop() {
        if let desktopApp = remoteApps.first(where: { $0.bundle_id == MultiWindowCaptureManager.fullDesktopBundleID }) {
            openApp(desktopApp)
        } else {
            fullDesktopIcon()
            let fallback = RemoteAppSummary(
                bundle_id: MultiWindowCaptureManager.fullDesktopBundleID,
                name: L10n.f("device.full_desktop_short", alias),
                pid: 0,
                window_count: 1,
                icon_png_b64: nil
            )
            openApp(fallback)
        }
    }

    func cleanupSessionWindows() {
        pasteTask?.cancel()
        pasteTask = nil
        deferredKeys.removeAll()
        visibility = RemoteWindowVisibility()
        lastFocus = nil
        audioPlayer.stop()
        resetAppIcons()
        latestVideoTelemetryByWindow.removeAll()
        link = nil
        isWanMode = false
        hostLockState = HostLockStateSnapshot()
        displayPreviews = DisplayPreviews()
        hostScreenPower = HostScreenPowerSnapshot()
        for task in earlyFallbackTasks.values {
            task.cancel()
        }
        earlyFallbackTasks.removeAll()
        earlyUnroutedVideo.removeAll()
        dockProxyManager.ipcServer.unbindAllRoutes(forSession: id)

        let allKeysToClose = activeDockKeys.union(
            knownWindows.keys.map { dockKey(for: "win-\($0)") }
        )
        for key in allKeysToClose {
            dockProxyManager.removeDockIcon(for: key)
        }

        windowToDockKey.removeAll()
        knownWindows.removeAll()
        windowToBundleID.removeAll()
        primaryWindowByBundleID.removeAll()
        openedBundleIDs.removeAll()
        lastOpenedBundleID = nil
        lastOpenedAtByBundleID.removeAll()
        pendingActivationUntilByAppKey.removeAll()
        activeDragSourceAppKey = nil
        nextCascadeSlot = 0
        openWindowCount = 0
        openPanes = []
    }

    // MARK: - Window Topology & Per-App Proxy Routing

    private func displayWindowTitle(_ rawTitle: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("device.remote_window") : trimmed
    }

    private func resolveCompositedIcon(for item: WindowTopologyItem) -> NSImage {
        if let customB64 = item.icon_png_b64, !customB64.isEmpty,
           let raw = IconCompositor.decodeBase64PNG(customB64) {
            return IconCompositor.compositeWithOpenUUBadge(raw)
        }
        if let bid = windowToBundleID[item.window_id],
           let icon = compositedIcons[bid] {
            return icon
        }
        if item.parent_window_id != 0,
           let bid = windowToBundleID[item.parent_window_id],
           let icon = compositedIcons[bid] {
            return icon
        }
        if let app = remoteApps.first(where: { !$0.name.isEmpty && (item.title == $0.name || item.title.hasPrefix($0.name)) }),
           let icon = compositedIcons[app.bundle_id] {
            return icon
        }
        if let first = compositedIcons.values.first {
            return first
        }
        return IconCompositor.compositeWithOpenUUBadge(nil)
    }

    private func bindBundleID(for item: WindowTopologyItem) {
        if windowToBundleID[item.window_id] != nil { return }
        if MultiWindowCaptureManager.isDesktopWindow(item.window_id) {
            windowToBundleID[item.window_id] = MultiWindowCaptureManager.desktopBundleID(for: item.window_id)
            return
        }
        if item.parent_window_id != 0, let parentBid = windowToBundleID[item.parent_window_id] {
            windowToBundleID[item.window_id] = parentBid
            return
        }
        if let app = remoteApps.first(where: {
            openedBundleIDs.contains($0.bundle_id) && !$0.name.isEmpty &&
            (item.title == $0.name || item.title.hasPrefix($0.name))
        }) {
            windowToBundleID[item.window_id] = app.bundle_id
            return
        }
        let nonDesktopOpened = openedBundleIDs.filter { !MultiWindowCaptureManager.isDesktopBundle($0) }
        if nonDesktopOpened.count == 1, let sole = nonDesktopOpened.first {
            windowToBundleID[item.window_id] = sole
            return
        }
        if openedBundleIDs.count == 1, let sole = openedBundleIDs.first,
           MultiWindowCaptureManager.extraDesktopIndex(ofBundle: sole) == nil {
            windowToBundleID[item.window_id] = sole
            return
        }
        if let last = lastOpenedBundleID, openedBundleIDs.contains(last) {
            let alreadyBound = windowToBundleID.values.contains(last)
            if !alreadyBound || item.kind == 0 {
                windowToBundleID[item.window_id] = last
            }
        }
    }

    private func pickPreferredClientPrimaryWindow(candidates: [WindowTopologyItem], bundleID: String) -> WindowTopologyItem? {
        guard !candidates.isEmpty else { return nil }
        let appName = remoteApps.first(where: { $0.bundle_id == bundleID })?.name ?? ""
        return candidates.max { a, b in
            let aMainApp = (a.icon_png_b64 ?? "").isEmpty
            let bMainApp = (b.icon_png_b64 ?? "").isEmpty
            if aMainApp != bMainApp { return !aMainApp && bMainApp }

            if !appName.isEmpty {
                let aTitle = a.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let bTitle = b.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let aExact = aTitle == appName
                let bExact = bTitle == appName
                if aExact != bExact { return !aExact && bExact }
                let aPrefix = aTitle.hasPrefix(appName)
                let bPrefix = bTitle.hasPrefix(appName)
                if aPrefix != bPrefix { return !aPrefix && bPrefix }
            }

            return (a.width * a.height) < (b.width * b.height)
        }
    }

    private func sendTopologySpec(for item: WindowTopologyItem, to appKey: String) {
        let myArea = item.width * item.height
        let isOverlayPreview = (item.kind == 2) && knownWindows.values.contains { other in
            other.window_id != item.window_id &&
            other.kind == 2 &&
            other.parent_window_id == item.parent_window_id &&
            (other.width * other.height) > myArea + 100
        }
        let hostOffset = Float((sessionIndex % 5) * 48)
        let winOffset = Float((nextCascadeSlot % 8) * 32)
        let spec = ParentToProxyWindowSpec(
            windowID: item.window_id,
            title: displayWindowTitle(item.title),
            kind: item.kind,
            parentWindowID: item.parent_window_id,
            relX: item.rel_x,
            relY: item.rel_y,
            width: item.width,
            height: item.height,
            isOverlayPreview: isOverlayPreview,
            suggestedOriginX: 180 + hostOffset + winOffset,
            suggestedOriginY: 220 - winOffset
        )
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(kind: .windowTopologyItem, windowSpec: spec),
            to: appKey
        )
    }

    private func reconcileRemoteWindows(_ rawRemoteWindows: [WindowTopologyItem]) {
        // Defensively normalize compact floating strips/popovers (e.g. WeChat 4.0 multi-sticker suggestion bar `352x136`)
        // to `kind = 2` even if an older remote Host misreported them as `kind = 1`, preventing the Client from spawning
        // a separate Dock proxy process and stealing foreground focus mid-IME composition.
        let remoteWindows: [WindowTopologyItem] = rawRemoteWindows.map { item in
            if item.kind == 1,
               item.parent_window_id != 0,
               (item.icon_png_b64 ?? "").isEmpty,
               (item.width < 200 || item.height < 200) {
                return WindowTopologyItem(
                    window_id: item.window_id,
                    parent_window_id: item.parent_window_id,
                    kind: 2,
                    rel_x: item.rel_x,
                    rel_y: item.rel_y,
                    width: item.width,
                    height: item.height,
                    title: item.title,
                    icon_png_b64: nil
                )
            }
            return item
        }
        let activeIDs = Set(remoteWindows.map(\.window_id))
        locallyClosedWindows = locallyClosedWindows.intersection(activeIDs)

        let trackedIDs = Set(knownWindows.keys).union(windowToDockKey.keys)
        for winID in trackedIDs where !activeIDs.contains(winID) {
            if let index = MultiWindowCaptureManager.extraDesktopIndex(of: winID), windowToDockKey[winID] != nil {
                lostDisplay = (index, CFAbsoluteTimeGetCurrent())
            }
            knownWindows.removeValue(forKey: winID)
            unbindWindow(winID, sendCloseToChild: true)
            dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(winID)"))
            if let bid = windowToBundleID.removeValue(forKey: winID) {
                if primaryWindowByBundleID[bid] == winID {
                    primaryWindowByBundleID.removeValue(forKey: bid)
                }
                if !windowToBundleID.values.contains(bid) {
                    primaryWindowByBundleID.removeValue(forKey: bid)
                    openedBundleIDs.remove(bid)
                    dockProxyManager.removeDockIcon(for: dockKey(for: bid))
                }
            }
        }

        // Bind primary windows first so child/secondary windows inherit `parent_window_id`'s bundle ID.
        for item in remoteWindows where item.kind == 0 {
            bindBundleID(for: item)
        }
        for item in remoteWindows where item.kind != 0 {
            bindBundleID(for: item)
        }

        let prevPrimaryByBundle = primaryWindowByBundleID
        let normalByBundle = Dictionary(grouping: remoteWindows.filter { $0.kind == 0 || $0.kind == 1 }) { item in
            windowToBundleID[item.window_id] ?? ""
        }
        for existingBid in Array(primaryWindowByBundleID.keys) {
            if (normalByBundle[existingBid] ?? []).isEmpty {
                primaryWindowByBundleID.removeValue(forKey: existingBid)
            }
        }
        for (bid, normals) in normalByBundle where !bid.isEmpty && !MultiWindowCaptureManager.isDesktopBundle(bid) {
            let bundleAppKey = dockKey(for: bid)
            // Keep an already-hosted bundle primary sticky so a live window never hops between proxy processes!
            if let sticky = normals.first(where: { windowToDockKey[$0.window_id] == bundleAppKey }) {
                primaryWindowByBundleID[bid] = sticky.window_id
                continue
            }
            let unhostedNormals = normals.filter { windowToDockKey[$0.window_id] == nil }
            if let explicitPrimary = unhostedNormals.first(where: { $0.kind == 0 }) {
                primaryWindowByBundleID[bid] = explicitPrimary.window_id
            } else if let elected = pickPreferredClientPrimaryWindow(candidates: unhostedNormals, bundleID: bid) {
                primaryWindowByBundleID[bid] = elected.window_id
            }
        }

        // First pass: normal windows (`kind == 0 || kind == 1` and full desktop)
        var newlyAnnouncedNormalIDs: [UInt32] = []
        for item in remoteWindows where item.kind != 2 {
            let prevItem = knownWindows[item.window_id]
            let wasPreviouslyKnown = prevItem != nil
            knownWindows[item.window_id] = item

            guard !locallyClosedWindows.contains(item.window_id) else { continue }

            let dockTitle = displayWindowTitle(item.title)
            let bid = windowToBundleID[item.window_id]

            if MultiWindowCaptureManager.isDesktopWindow(item.window_id) {
                let desktopBid = MultiWindowCaptureManager.desktopBundleID(for: item.window_id)
                let key = dockKey(for: desktopBid)
                let icon = compositedIcons[desktopBid] ?? resolveCompositedIcon(for: item)
                if item.window_id == MultiWindowCaptureManager.fullDesktopWindowID, remoteDisplays.count >= 2,
                   let matchedDisplay = remoteDisplay(inDesktopTitle: item.title),
                   matchedDisplay.windowID != activeDisplayWindowID {
                    activeDisplayWindowID = matchedDisplay.windowID
                    pushDisplaysToDesktopProxies()
                }
                // 不是从本机打开的桌面，之前的画面都没收，要重新要一帧。
                if openedBundleIDs.insert(desktopBid).inserted {
                    bridge.requestKeyframe(windowID: item.window_id)
                }
                dockProxyManager.ensureDockIcon(for: key, title: dockTitle, compositedIcon: icon)
                if windowToDockKey[item.window_id] == nil {
                    nextCascadeSlot += 1
                }
                sendTopologySpec(for: item, to: key)
                bindWindow(item.window_id, to: key)
                flushEarlyVideoIfAny(for: item.window_id, to: key)
                continue
            }

            let targetKey: String
            if let stickyKey = windowToDockKey[item.window_id] {
                targetKey = stickyKey
            } else if let bid, primaryWindowByBundleID[bid] == item.window_id {
                targetKey = dockKey(for: bid)
            } else {
                targetKey = dockKey(for: "win-\(item.window_id)")
            }

            if let bid, targetKey == dockKey(for: bid) {
                dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(item.window_id)"))
                let prevPrimaryID = prevPrimaryByBundle[bid]
                openedBundleIDs.insert(bid)
                if let b64 = item.icon_png_b64, !b64.isEmpty {
                    let icon = resolveCompositedIcon(for: item)
                    dockProxyManager.ensureDockIcon(for: targetKey, title: dockTitle, compositedIcon: icon)
                    if b64 != prevItem?.icon_png_b64 || prevPrimaryID != item.window_id {
                        dockProxyManager.updateIcon(icon, for: targetKey)
                    }
                    if !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        dockProxyManager.updateTitle(dockTitle, for: targetKey)
                    }
                } else if bid.localizedCaseInsensitiveContains("AppEx") {
                    let icon = resolveCompositedIcon(for: item)
                    dockProxyManager.ensureDockIcon(for: targetKey, title: dockTitle, compositedIcon: icon)
                    if !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        dockProxyManager.updateTitle(dockTitle, for: targetKey)
                    }
                } else {
                    let appSummary = remoteApps.first(where: { $0.bundle_id == bid })
                    let canonicalTitle = (appSummary?.name.isEmpty == false) ? appSummary!.name : dockTitle
                    let canonicalIcon = compositedIcons[bid] ?? resolveCompositedIcon(for: item)
                    dockProxyManager.ensureDockIcon(for: targetKey, title: canonicalTitle, compositedIcon: canonicalIcon)
                    if !(prevItem?.icon_png_b64 ?? "").isEmpty || (prevPrimaryID != nil && prevPrimaryID != item.window_id) {
                        dockProxyManager.updateIcon(canonicalIcon, for: targetKey)
                    }
                }
            } else {
                let icon = resolveCompositedIcon(for: item)
                dockProxyManager.ensureDockIcon(for: targetKey, title: dockTitle, compositedIcon: icon)
                if (item.icon_png_b64 ?? "") != (prevItem?.icon_png_b64 ?? "") {
                    dockProxyManager.updateIcon(icon, for: targetKey)
                }
                if prevItem != nil && item.title != prevItem?.title && !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    dockProxyManager.updateTitle(dockTitle, for: targetKey)
                }
            }

            if windowToDockKey[item.window_id] == nil {
                nextCascadeSlot += 1
            }
            sendTopologySpec(for: item, to: targetKey)
            bindWindow(item.window_id, to: targetKey)
            flushEarlyVideoIfAny(for: item.window_id, to: targetKey)

            if !wasPreviouslyKnown {
                newlyAnnouncedNormalIDs.append(item.window_id)
                let hasPending = (pendingActivationUntilByAppKey[targetKey] ?? 0) >= CFAbsoluteTimeGetCurrent()
                if hasPending || dockProxyManager.isOpenUUOrProxyFrontmost(forSessionPrefix: "\(id)::") {
                    pendingActivationUntilByAppKey[targetKey] = CFAbsoluteTimeGetCurrent() + 2.5
                    if dockProxyManager.ipcServer.childPID(for: targetKey) != nil {
                        dockProxyManager.activateAndFocus(
                            appKey: targetKey,
                            windowID: item.window_id,
                            retryUntilFrontmost: hasPending
                        )
                    }
                }
            }
        }

        // Second pass: floating popovers (`kind == 2`) route into the EXACT same proxy process as their parent window!
        for item in remoteWindows where item.kind == 2 {
            knownWindows[item.window_id] = item
            guard !locallyClosedWindows.contains(item.window_id) else { continue }

            let parentKey: String? = {
                if item.parent_window_id != 0, let pk = windowToDockKey[item.parent_window_id] {
                    return pk
                }
                if let bid = windowToBundleID[item.window_id] {
                    let bundleKey = dockKey(for: bid)
                    if windowToDockKey.values.contains(bundleKey) {
                        return bundleKey
                    }
                    if let anyWinForBid = windowToBundleID.first(where: { $0.value == bid && windowToDockKey[$0.key] != nil })?.key {
                        return windowToDockKey[anyWinForBid]
                    }
                }
                return windowToDockKey.values.first
            }()

            if let targetKey = parentKey {
                sendTopologySpec(for: item, to: targetKey)
                bindWindow(item.window_id, to: targetKey)
                flushEarlyVideoIfAny(for: item.window_id, to: targetKey)
            }
        }

        // Proactively request IDR keyframes for newly announced normal windows (e.g. static photo viewer) if needed.
        for pendingID in newlyAnnouncedNormalIDs {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, self.phase.isConnected,
                      self.knownWindows[pendingID] != nil,
                      !self.locallyClosedWindows.contains(pendingID),
                      !self.dockProxyManager.ipcServer.hasSeenVideo(sessionID: self.id, windowID: pendingID) else { return }
                self.bridge.requestKeyframe(windowID: pendingID)
                try? await Task.sleep(for: .milliseconds(420))
                guard self.phase.isConnected,
                      self.knownWindows[pendingID] != nil,
                      !self.locallyClosedWindows.contains(pendingID),
                      !self.dockProxyManager.ipcServer.hasSeenVideo(sessionID: self.id, windowID: pendingID) else { return }
                self.bridge.requestKeyframe(windowID: pendingID)
            }
        }

        // Clean up any bundle-level Dock icon whose primary window closed while only a sticky secondary `win-<id>` remained
        // (unless the user just clicked `openApp` within the last 3.5 seconds and Host is still launching it).
        let now = CFAbsoluteTimeGetCurrent()
        for bid in Array(openedBundleIDs) {
            let bundleKey = dockKey(for: bid)
            let hasBoundWindow = windowToDockKey.values.contains(bundleKey)
            let recentlyOpened = (now - (lastOpenedAtByBundleID[bid] ?? 0)) < 3.5
            if !hasBoundWindow && !recentlyOpened {
                dockProxyManager.removeDockIcon(for: bundleKey)
                if !windowToBundleID.values.contains(bid) {
                    openedBundleIDs.remove(bid)
                }
            }
        }

        if remoteWindows.isEmpty {
            for bid in Array(openedBundleIDs) where (now - (lastOpenedAtByBundleID[bid] ?? 0)) >= 3.5 {
                dockProxyManager.removeDockIcon(for: dockKey(for: bid))
                openedBundleIDs.remove(bid)
            }
            primaryWindowByBundleID.removeAll()
        }

        openPrimaryIfDisplayLost()
        recomputeOpenWindowCount()
    }

    private func flushEarlyVideoIfAny(for windowID: UInt32, to appKey: String) {
        earlyFallbackTasks.removeValue(forKey: windowID)?.cancel()
        guard let queued = earlyUnroutedVideo.removeValue(forKey: windowID), !queued.isEmpty else {
            return
        }
        for pkt in queued {
            dockProxyManager.ipcServer.sendVideoPacket(pkt, to: appKey, sessionID: id)
        }
    }

    func focusWindows(subKey: String, fallbackAppName: String = "", fromNotification: Bool = false) {
        if subKey.hasPrefix("win-"),
           let winID = UInt32(subKey.dropFirst(4)) {
            let key = windowToDockKey[winID] ?? dockKey(for: subKey)
            if dockProxyManager.hasRunningProxy(for: key) {
                if let bundle = windowToBundleID[winID] { recordIconUse(bundle) }
                dockProxyManager.activateAndFocus(
                    appKey: key,
                    windowID: winID,
                    retryUntilFrontmost: fromNotification
                )
                return
            }
        }

        let bundleKey = dockKey(for: subKey)
        if windowToDockKey.values.contains(bundleKey),
           dockProxyManager.hasRunningProxy(for: bundleKey) {
            recordIconUse(subKey)
            dockProxyManager.activateAndFocus(
                appKey: bundleKey,
                windowID: primaryWindowByBundleID[subKey],
                retryUntilFrontmost: fromNotification
            )
            return
        }

        // Fallback: focus any secondary window belonging to this bundle ID
        for (winID, bid) in windowToBundleID where bid.caseInsensitiveCompare(subKey) == .orderedSame && !locallyClosedWindows.contains(winID) {
            if let key = windowToDockKey[winID], dockProxyManager.hasRunningProxy(for: key) {
                recordIconUse(bid)
                dockProxyManager.activateAndFocus(
                    appKey: key,
                    windowID: winID,
                    retryUntilFrontmost: fromNotification
                )
                return
            }
        }

        if let app = findRemoteApp(bundleID: subKey) {
            openApp(app, fromNotification: fromNotification)
        } else if !subKey.isEmpty, !subKey.hasPrefix("win-") {
            openAppByBundleID(subKey, fallbackName: fallbackAppName, fromNotification: fromNotification)
        }
    }

    func closeWindows(subKey: String) {
        if subKey.hasPrefix("win-"),
           let winID = UInt32(subKey.dropFirst(4)) {
            dockProxyManager.removeDockIcon(for: dockKey(for: subKey))
            locallyClosedWindows.insert(winID)
            unbindWindow(winID, sendCloseToChild: true)
            bridge.sendKey(windowID: winID, keyCode: 13, isDown: true, isRepeat: false, modifiers: 8 | 256)
            bridge.sendKey(windowID: winID, keyCode: 13, isDown: false, isRepeat: false, modifiers: 8 | 256)
            recomputeOpenWindowCount()
            return
        }

        openedBundleIDs.remove(subKey)
        primaryWindowByBundleID.removeValue(forKey: subKey)
        dockProxyManager.removeDockIcon(for: dockKey(for: subKey))
        // Every desktop window is titled after the same machine, so never match those by name.
        let appName = MultiWindowCaptureManager.isDesktopBundle(subKey)
            ? "" : remoteApps.first(where: { $0.bundle_id == subKey })?.name ?? ""
        for (winID, _) in Array(windowToDockKey) {
            let winTitle = knownWindows[winID]?.title ?? ""
            if windowToBundleID[winID] == subKey || (!appName.isEmpty && winTitle.hasPrefix(appName)) {
                unbindWindow(winID, sendCloseToChild: true)
                windowToBundleID.removeValue(forKey: winID)
                dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(winID)"))
                bridge.stopRemoteSession(windowID: winID)
            }
        }
        recomputeOpenWindowCount()
    }
}
