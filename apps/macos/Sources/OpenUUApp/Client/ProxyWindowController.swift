import AppKit
import AVFoundation
import Foundation

/// Dedicated `NSWindow` subclass for remote proxy windows so `MainPanelCoordinator` can cleanly distinguish
/// remote app windows from OpenUU's own main control panel window during Dock clicks and app activation.
final class RemoteProxyNSWindow: NSWindow {
    var isFloatingPopover = false

    override var canBecomeKey: Bool { !isFloatingPopover }
    override var canBecomeMain: Bool { !isFloatingPopover }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            MainPanelCoordinator.shared.markRemoteWindowFocusRequested()
        default:
            break
        }
        super.sendEvent(event)
    }
}

enum WindowsQuickKeyAction: Int {
    case ctrlAltDel = 1
    case taskManager = 2
    case altTab = 3
    case altF4 = 4
    case winD = 5
    case winR = 6
    case copy = 7
    case paste = 8
    case typeClipboard = 9
}

/// Native macOS proxy window that renders the remote app like a local Coherence window,
/// forwarding mouse/scroll/keyboard events and supporting native local Chinese IME input.
@MainActor
final class ProxyWindowController: NSWindowController, NSWindowDelegate {
    let renderer: VideoDisplayRenderer
    private let bridge: any ProxyInputSink
    private let interactiveView: ProxyInteractiveView
    private var currentWindowID: UInt32 = 0
    private var hasAutoSized = false
    private var lastReceivedPixelSize: (width: UInt16, height: UInt16)?
    private(set) var isFloatingPopover = false
    private(set) var isOverlayPreview = false
    var hasKnownTopologySpec = true
    var shouldSuppressFocusSteal: (() -> Bool)?
    var hasActiveMarkedText: Bool { interactiveView.hasMarkedText() }
    var remoteLogicalSize: CGSize { interactiveView.remoteLogicalSize }
    private var popoverPlacement: (parentFrame: NSRect, relX: CGFloat, relY: CGFloat, fallbackSize: CGSize)?
    var onWindowClosedByUser: ((UInt32) -> Void)?
    var onWindowMovedByUser: (() -> Void)?
    var onFirstNormalWindowShown: ((UInt32) -> Void)?
    var onVisibilityChanged: (() -> Void)?
    private var wasWindowOccluded = false
    private var lastResignedKeyAt: CFAbsoluteTime = 0
    var onToggleAudioMute: (() -> Void)? {
        get { interactiveView.onToggleAudioMute }
        set { interactiveView.onToggleAudioMute = newValue }
    }
    var onSelectQualityMode: ((StreamQualityMode) -> Void)? {
        get { interactiveView.onSelectQualityMode }
        set { interactiveView.onSelectQualityMode = newValue }
    }
    var onSelectMouseMode: ((SingleWindowMouseMode) -> Void)? {
        get { interactiveView.onSelectMouseMode }
        set { interactiveView.onSelectMouseMode = newValue }
    }
    var onRequestHostScreenOff: ((Bool) -> Void)? {
        get { interactiveView.onRequestHostScreenOff }
        set { interactiveView.onRequestHostScreenOff = newValue }
    }
    var onBeforePasteShortcut: (() -> Void)? {
        get { interactiveView.onBeforePasteShortcut }
        set { interactiveView.onBeforePasteShortcut = newValue }
    }
    var onTelemetrySnapshot: ((VideoStreamTelemetry) -> Void)? {
        get { interactiveView.onTelemetrySnapshot }
        set { interactiveView.onTelemetrySnapshot = newValue }
    }
    private static let detachedBarPrefKey = "openuu.proxyTitlebarDetached"
    private static let captureSystemShortcutsPrefKey = "openuu.fullDesktopCaptureSystemShortcuts"
    private var isTitlebarDetached = false
    private var isSystemShortcutCaptureEnabled = true
    private var systemShortcutTap: FullDesktopSystemShortcutTap?
    private var detachedBarPanel: NSPanel?
    private var detachedBarView: HoverTitlebarView?
    private var currentTitle: String = ""
    private var currentAudioMuted = false
    private var currentQualityMode: StreamQualityMode = .auto
    private var currentMouseMode: SingleWindowMouseMode = .full
    private var currentRemoteHostOS: String = ""
    private var currentHostScreenPower = HostScreenPowerSnapshot()
    private var currentHostLockState = HostLockStateSnapshot()
    var onRequestHostUnlock: (() -> Void)?
    var onRequestOpenFullDesktop: (() -> Void)?
    var onSelectHostDisplay: ((UInt32) -> Void)?
    private var currentHostDisplays: [HostDisplayOptionSnapshot] = []
    private var currentSelectedDisplayWindowID: UInt32 = MultiWindowCaptureManager.fullDesktopWindowID
    private var isClosingProgrammatically = false
    private var isLiveResizing = false
    private var isApplyingProgrammaticFrame = false
    private var lastRemoteResizeSentAt: CFAbsoluteTime = 0
    private var lastUserResizeEndedAt: CFAbsoluteTime = 0
    private var settleAspectTask: Task<Void, Never>?
    private var displayReadyWatchdogTask: Task<Void, Never>?

    init(
        bridge: any ProxyInputSink,
        renderer: VideoDisplayRenderer = VideoDisplayRenderer(),
        title: String = "SoloPane Remote App",
        origin: NSPoint = NSPoint(x: 200, y: 200),
        isFloatingPopover: Bool = false,
        isOverlayPreview: Bool = false,
        isFullDesktopProxy: Bool = false,
        onDebugLog: ((String) -> Void)? = nil
    ) {
        self.bridge = bridge
        self.renderer = renderer
        self.isFloatingPopover = isFloatingPopover
        self.isOverlayPreview = isOverlayPreview
        self.interactiveView = ProxyInteractiveView(
            bridge: bridge, renderer: renderer, isFullDesktopProxy: isFullDesktopProxy, onDebugLog: onDebugLog
        )
        self.interactiveView.isFloatingPopover = isFloatingPopover

        let window = RemoteProxyNSWindow(
            contentRect: NSRect(x: origin.x, y: origin.y, width: 960, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isFloatingPopover = isFloatingPopover
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = isFloatingPopover
        window.level = isFloatingPopover ? (isOverlayPreview ? .popUpMenu : .floating) : .normal
        window.ignoresMouseEvents = isFloatingPopover && isOverlayPreview
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = interactiveView
        window.initialFirstResponder = interactiveView
        self.currentTitle = title
        self.isTitlebarDetached = !isFloatingPopover && UserDefaults.standard.bool(forKey: Self.detachedBarPrefKey)
        self.isSystemShortcutCaptureEnabled = (UserDefaults.standard.object(forKey: Self.captureSystemShortcutsPrefKey) as? Bool) ?? true
        super.init(window: window)
        window.delegate = self
        window.makeFirstResponder(interactiveView)
        interactiveView.updateTitle(title)
        interactiveView.isHoverBarSuppressed = isTitlebarDetached
        interactiveView.onToggleDockBar = { [weak self] in
            self?.setTitlebarDetached(true)
        }
        interactiveView.onToggleShortcutCapture = { [weak self] in
            self?.toggleSystemShortcutCapture()
        }
        interactiveView.onSendWindowsQuickKey = { [weak self] action in
            self?.sendWindowsQuickKey(action)
        }
        if renderer.onRequestKeyframe == nil {
            renderer.onRequestKeyframe = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.currentWindowID != 0 else { return }
                    self.bridge.requestKeyframe(windowID: self.currentWindowID)
                }
            }
        }
    }

    func updateWindowTitle(_ title: String) {
        currentTitle = title
        window?.title = title
        interactiveView.updateTitle(title)
        detachedBarView?.setTitle(title)
    }

    func refreshLocalizedStrings() {
        interactiveView.refreshLocalizedStrings()
        detachedBarView?.refreshLocalizedStrings()
    }

    private func setTitlebarDetached(_ detached: Bool, persist: Bool = true) {
        guard !isFloatingPopover else { return }
        isTitlebarDetached = detached
        if persist {
            UserDefaults.standard.set(detached, forKey: Self.detachedBarPrefKey)
        }
        interactiveView.isHoverBarSuppressed = detached
        if detached {
            ensureDetachedBarAttached()
            repositionDetachedBar()
        } else {
            teardownDetachedBar()
        }
    }

    private func ensureDetachedBarAttached() {
        guard isTitlebarDetached, !isFloatingPopover, let parent = window, parent.isVisible else { return }
        if detachedBarPanel == nil {
            let barView = HoverTitlebarView()
            barView.setDetached(true)
            barView.setTitle(currentTitle)
            barView.setAudioMuted(currentAudioMuted)
            barView.setQualityMode(currentQualityMode)
            barView.setMouseMode(currentMouseMode)
            barView.setFullDesktopMode(MultiWindowCaptureManager.isDesktopWindow(currentWindowID))
            barView.setRemoteHostOS(currentRemoteHostOS)
            barView.setHostScreenPower(currentHostScreenPower)
            barView.setHostDisplays(currentHostDisplays, selectedWindowID: currentSelectedDisplayWindowID)
            barView.onSelectHostDisplay = { [weak self] displayWinID in
                self?.onSelectHostDisplay?(displayWinID)
            }
            barView.setSystemShortcutCapture(
                enabled: isSystemShortcutCaptureEnabled,
                active: systemShortcutTap?.isRunning == true,
                needsPermission: isSystemShortcutCaptureEnabled && !FullDesktopSystemShortcutTap.hasAccessibilityPermission
            )
            barView.dragTargetWindow = parent
            barView.onCloseClicked = { [weak self] in
                self?.window?.close()
            }
            barView.onCloseRemoteClicked = { [weak self] in
                guard let self, self.currentWindowID != 0,
                      !MultiWindowCaptureManager.isDesktopWindow(self.currentWindowID) else { return }
                self.bridge.sendKey(windowID: self.currentWindowID, keyCode: 13 /* W */, isDown: true, isRepeat: false, modifiers: 8 | 256)
                self.bridge.sendKey(windowID: self.currentWindowID, keyCode: 13 /* W */, isDown: false, isRepeat: false, modifiers: 8 | 256)
            }
            barView.onMuteClicked = { [weak self] in
                self?.onToggleAudioMute?()
            }
            barView.onSelectQualityMode = { [weak self] mode in
                self?.onSelectQualityMode?(mode)
            }
            barView.onSelectMouseMode = { [weak self] mode in
                self?.onSelectMouseMode?(mode)
            }
            barView.onRequestHostScreenOff = { [weak self] screenOff in
                self?.onRequestHostScreenOff?(screenOff)
            }
            barView.onToggleDockClicked = { [weak self] in
                self?.setTitlebarDetached(false)
            }
            barView.onToggleShortcutCaptureClicked = { [weak self] in
                self?.toggleSystemShortcutCapture()
            }
            barView.onSendWindowsQuickKey = { [weak self] action in
                self?.sendWindowsQuickKey(action)
            }

            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: HoverTitlebarView.height),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.contentView = barView
            detachedBarView = barView
            detachedBarPanel = panel
        }
        if let panel = detachedBarPanel {
            detachedBarView?.dragTargetWindow = parent
            if panel.parent !== parent {
                parent.addChildWindow(panel, ordered: .above)
            }
            repositionDetachedBar()
            panel.orderFront(nil)
        }
    }

    private func teardownDetachedBar() {
        if let panel = detachedBarPanel {
            if let parent = panel.parent {
                parent.removeChildWindow(panel)
            }
            panel.orderOut(nil)
            panel.close()
        }
        detachedBarPanel = nil
        detachedBarView = nil
    }

    private func repositionDetachedBar() {
        guard isTitlebarDetached, !isFloatingPopover,
              let parent = window, let panel = detachedBarPanel else { return }
        let barWidth = min(max(396, parent.frame.width * 0.62), 520)
        let barHeight = HoverTitlebarView.height
        let gap: CGFloat = 6

        let screen = parent.screen ?? NSScreen.main
        let visible = screen?.visibleFrame
        let isFullScreen = parent.styleMask.contains(.fullScreen)

        var x = parent.frame.midX - barWidth / 2
        var y = parent.frame.maxY + gap

        if let visible {
            x = min(max(x, visible.minX + 6), max(visible.minX + 6, visible.maxX - barWidth - 6))
            if isFullScreen || (y + barHeight > visible.maxY - 2) {
                let belowY = parent.frame.minY - barHeight - gap
                if !isFullScreen && belowY >= visible.minY + 2 {
                    y = belowY
                } else {
                    y = visible.minY + 8
                }
            }
        }

        let targetFrame = NSRect(x: round(x), y: round(y), width: round(barWidth), height: barHeight)
        if abs(panel.frame.minX - targetFrame.minX) > 0.5 ||
           abs(panel.frame.minY - targetFrame.minY) > 0.5 ||
           abs(panel.frame.width - targetFrame.width) > 0.5 ||
           abs(panel.frame.height - targetFrame.height) > 0.5 {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func toggleSystemShortcutCapture() {
        guard !isFloatingPopover, MultiWindowCaptureManager.isDesktopWindow(currentWindowID) else { return }
        if isSystemShortcutCaptureEnabled && systemShortcutTap?.isRunning != true && !FullDesktopSystemShortcutTap.hasAccessibilityPermission {
            FullDesktopSystemShortcutTap.promptAccessibilityPermission()
            syncSystemShortcutTapState()
            return
        }
        isSystemShortcutCaptureEnabled.toggle()
        UserDefaults.standard.set(isSystemShortcutCaptureEnabled, forKey: Self.captureSystemShortcutsPrefKey)
        syncSystemShortcutTapState()
    }

    private func syncSystemShortcutTapState() {
        let isFullDesktop = !isFloatingPopover && MultiWindowCaptureManager.isDesktopWindow(currentWindowID)
        if isFullDesktop && isSystemShortcutCaptureEnabled, let win = window {
            if systemShortcutTap == nil {
                systemShortcutTap = FullDesktopSystemShortcutTap(
                    window: win,
                    bridge: bridge,
                    windowIDProvider: { [weak self] in self?.currentWindowID ?? 0 }
                )
            }
            let running = systemShortcutTap?.start() ?? false
            let needsPerm = !running && !FullDesktopSystemShortcutTap.hasAccessibilityPermission
            interactiveView.setSystemShortcutCapture(enabled: true, active: running, needsPermission: needsPerm)
            detachedBarView?.setSystemShortcutCapture(enabled: true, active: running, needsPermission: needsPerm)
        } else {
            systemShortcutTap?.stop()
            systemShortcutTap = nil
            interactiveView.setSystemShortcutCapture(enabled: isSystemShortcutCaptureEnabled, active: false, needsPermission: false)
            detachedBarView?.setSystemShortcutCapture(enabled: isSystemShortcutCaptureEnabled, active: false, needsPermission: false)
        }
    }

    func closeProgrammatically() {
        isClosingProgrammatically = true
        displayReadyWatchdogTask?.cancel()
        displayReadyWatchdogTask = nil
        interactiveView.releaseAllTrackedKeys()
        systemShortcutTap?.stop()
        systemShortcutTap = nil
        teardownDetachedBar()
        window?.close()
    }

    var onFocusAndOcclusionChanged: ((UInt32, Bool, Bool, Bool) -> Void)?

    private func reportVisibility() {
        guard !isFloatingPopover, currentWindowID != 0, let win = window else { return }
        let hidden = win.isMiniaturized || !win.occlusionState.contains(.visible)
        onFocusAndOcclusionChanged?(currentWindowID, win.isKeyWindow && !hidden, hidden, false)
    }

    private func removeVisibility(for id: UInt32) {
        guard !isFloatingPopover, id != 0 else { return }
        onFocusAndOcclusionChanged?(id, false, false, true)
    }

    func windowWillClose(_ notification: Notification) {
        removeVisibility(for: currentWindowID)
        onFocusAndOcclusionChanged = nil
        displayReadyWatchdogTask?.cancel()
        displayReadyWatchdogTask = nil
        interactiveView.releaseAllTrackedKeys()
        systemShortcutTap?.stop()
        systemShortcutTap = nil
        teardownDetachedBar()
        if !isClosingProgrammatically, currentWindowID != 0 {
            onWindowClosedByUser?(currentWindowID)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        reportVisibility()
        if !isFloatingPopover, let win = window, win.firstResponder !== interactiveView {
            win.makeFirstResponder(interactiveView)
        }
        if !isFloatingPopover && MultiWindowCaptureManager.isDesktopWindow(currentWindowID) {
            syncSystemShortcutTapState()
        }
        if currentWindowID != 0 {
            if isDisplayLayerStillBlank() {
                renderer.flushAndRequestKeyframe()
                armDisplayReadyWatchdog()
            } else if lastResignedKeyAt > 0 && (CFAbsoluteTimeGetCurrent() - lastResignedKeyAt) >= 1.2 {
                renderer.refreshAfterWindowWake(idleThresholdSec: 1.2)
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        reportVisibility()
        lastResignedKeyAt = CFAbsoluteTimeGetCurrent()
        interactiveView.releaseAllTrackedKeys()
        systemShortcutTap?.handleWindowResignedKey()
    }

    func windowDidMove(_ notification: Notification) {
        if !isFloatingPopover {
            repositionDetachedBar()
            onWindowMovedByUser?()
        }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        interactiveView.updateDisplayMetrics()
        if !isFloatingPopover {
            repositionDetachedBar()
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        reportVisibility()
        wasWindowOccluded = true
        detachedBarPanel?.orderOut(nil)
        onVisibilityChanged?()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        reportVisibility()
        wasWindowOccluded = false
        ensureDetachedBarAttached()
        if currentWindowID != 0 {
            renderer.refreshAfterWindowWake(idleThresholdSec: 0)
        }
        onVisibilityChanged?()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        reportVisibility()
        let isVisibleNow = window?.occlusionState.contains(.visible) == true
        if !isVisibleNow {
            wasWindowOccluded = true
        } else if wasWindowOccluded {
            wasWindowOccluded = false
            if currentWindowID != 0 {
                renderer.refreshAfterWindowWake(idleThresholdSec: 0.8)
            }
        }
        onVisibilityChanged?()
    }

    func notifySurfacedFromDock() {
        if !isFloatingPopover, let win = window, win.firstResponder !== interactiveView {
            win.makeFirstResponder(interactiveView)
        }
        if currentWindowID != 0 {
            if isDisplayLayerStillBlank() {
                renderer.flushAndRequestKeyframe()
                armDisplayReadyWatchdog()
            } else {
                renderer.refreshAfterWindowWake(idleThresholdSec: 0.5)
            }
        }
        onVisibilityChanged?()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if !isFloatingPopover {
            repositionDetachedBar()
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if !isFloatingPopover {
            repositionDetachedBar()
        }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard !isFloatingPopover else { return }
        isLiveResizing = true
        settleAspectTask?.cancel()
        settleAspectTask = nil
    }

    func windowDidResize(_ notification: Notification) {
        if !isFloatingPopover {
            repositionDetachedBar()
        }
        guard !isFloatingPopover, isLiveResizing, !isApplyingProgrammaticFrame,
              let win = window, currentWindowID != 0,
              !MultiWindowCaptureManager.isDesktopWindow(currentWindowID) else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastRemoteResizeSentAt < 0.075 {
            return
        }
        lastRemoteResizeSentAt = now
        let size = win.contentLayoutRect.size
        bridge.sendResizeWindow(windowID: currentWindowID, width: Float(size.width), height: Float(size.height))
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !isFloatingPopover, let win = window, currentWindowID != 0 else { return }
        isLiveResizing = false
        lastUserResizeEndedAt = CFAbsoluteTimeGetCurrent()
        if !MultiWindowCaptureManager.isDesktopWindow(currentWindowID) {
            let finalSize = win.contentLayoutRect.size
            bridge.sendResizeWindow(windowID: currentWindowID, width: Float(finalSize.width), height: Float(finalSize.height))
        }

        // After giving Host ~280ms to resize and send updated frames, check whether Host matched our size.
        // If Host hit its max (already maximized) or min size (or is non-resizable), snap local preview
        // window to the remote aspect ratio so pure zoomed/scaled preview never looks distorted.
        settleAspectTask?.cancel()
        settleAspectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard let self, !Task.isCancelled, !self.isLiveResizing, let win = self.window else { return }
            let remote = self.interactiveView.remoteLogicalSize
            guard remote.width > 10, remote.height > 10 else { return }
            let local = win.contentLayoutRect.size
            // A near match can still resample every glyph. Only snap a confirmed native-size stream.
            if abs(local.width - remote.width) <= 6 && abs(local.height - remote.height) <= 6 {
                let frame = NSRect(x: win.frame.minX, y: win.frame.maxY - remote.height,
                                   width: remote.width, height: remote.height)
                guard local != remote, !MultiWindowCaptureManager.isDesktopWindow(self.currentWindowID),
                      !win.styleMask.contains(.fullScreen), win.screen?.visibleFrame.contains(frame) == true,
                      self.interactiveView.encodedSize == win.convertToBacking(frame).size else { return }
                self.isApplyingProgrammaticFrame = true
                win.setFrame(frame, display: true)
                self.isApplyingProgrammaticFrame = false
                return
            }
            let remoteAspect = remote.width / remote.height
            let localAspect = local.width / max(1, local.height)
            guard abs(localAspect - remoteAspect) > 0.015 else { return }

            // Preserve width (or fit height to screen) and keep the top-left anchor stable.
            var fittedW = local.width
            var fittedH = round(fittedW / remoteAspect)
            if let visible = (win.screen ?? NSScreen.main)?.visibleFrame {
                let maxH = max(200, visible.height - 20)
                if fittedH > maxH {
                    fittedH = maxH
                    fittedW = round(fittedH * remoteAspect)
                }
            }
            let topY = win.frame.maxY
            let newFrame = NSRect(x: win.frame.minX, y: topY - fittedH, width: fittedW, height: fittedH)
            self.isApplyingProgrammaticFrame = true
            win.setFrame(newFrame, display: true, animate: true)
            self.isApplyingProgrammaticFrame = false
        }
    }

    func configureFloatingPopover(isFloating: Bool, isOverlayPreview: Bool) {
        self.isFloatingPopover = isFloating
        self.isOverlayPreview = isOverlayPreview
        interactiveView.isFloatingPopover = isFloating
        guard let win = window else { return }
        if let proxyWin = win as? RemoteProxyNSWindow {
            proxyWin.isFloatingPopover = isFloating
        }
        win.hidesOnDeactivate = isFloating
        if isFloating {
            teardownDetachedBar()
            // Secondary hover preview popovers (e.g. WeChat sticker hover preview above the emoji picker)
            // sit at `.popUpMenu` level (above `.floating`) and ignore local mouse events so hovering inside
            // the emoji picker underneath is never interrupted.
            win.level = isOverlayPreview ? .popUpMenu : .floating
            win.ignoresMouseEvents = isOverlayPreview
            if win.isKeyWindow {
                win.resignKey()
            }
        } else {
            win.level = .normal
            win.ignoresMouseEvents = false
        }
    }

    private static func clampedPopoverFrame(
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat,
        parentFrame: NSRect,
        fallbackScreen: NSScreen?
    ) -> NSRect {
        let anchorCenter = NSPoint(x: parentFrame.midX, y: parentFrame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorCenter) })
            ?? fallbackScreen
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            return NSRect(x: x, y: y, width: width, height: height)
        }
        let w = min(width, max(50, visible.width - 12))
        let h = min(height, max(50, visible.height - 12))
        let cx = min(max(x, visible.minX + 6), max(visible.minX + 6, visible.maxX - w - 6))
        let cy = min(max(y, visible.minY + 6), max(visible.minY + 6, visible.maxY - h - 6))
        return NSRect(x: cx, y: cy, width: w, height: h)
    }

    func updatePopoverPlacement(parentFrame: NSRect, relX: CGFloat, relY: CGFloat, fallbackSize: CGSize) {
        popoverPlacement = (parentFrame, relX, relY, fallbackSize)
        guard isFloatingPopover, let win = window else { return }
        let targetW = hasAutoSized ? interactiveView.remoteLogicalSize.width : max(50, fallbackSize.width)
        let targetH = hasAutoSized ? interactiveView.remoteLogicalSize.height : max(50, fallbackSize.height)
        let x = parentFrame.minX + relX
        let y = parentFrame.maxY - relY - targetH
        let newFrame = Self.clampedPopoverFrame(
            x: x,
            y: y,
            width: targetW,
            height: targetH,
            parentFrame: parentFrame,
            fallbackScreen: win.screen
        )
        if abs(win.frame.minX - newFrame.minX) > 0.5 ||
           abs(win.frame.minY - newFrame.minY) > 0.5 ||
           abs(win.frame.width - newFrame.width) > 0.5 ||
           abs(win.frame.height - newFrame.height) > 0.5 {
            win.setFrame(newFrame, display: true)
        }
        if isOverlayPreview && hasAutoSized && NSApp.isActive {
            win.orderFront(nil)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func completeDeferredAutoSizeIfNeeded() {
        guard hasKnownTopologySpec, !hasAutoSized,
              let px = lastReceivedPixelSize, currentWindowID != 0 else {
            return
        }
        syncRemoteFrameSize(windowID: currentWindowID, width: px.width, height: px.height)
    }

    func syncRemoteFrameSize(windowID: UInt32, width: UInt16, height: UInt16) {
        let previousWindowID = currentWindowID
        let windowIDChanged = previousWindowID != windowID
        currentWindowID = windowID
        interactiveView.remoteWindowID = windowID
        detachedBarView?.setFullDesktopMode(MultiWindowCaptureManager.isDesktopWindow(windowID))
        if windowIDChanged {
            removeVisibility(for: previousWindowID)
            reportVisibility()
            syncSystemShortcutTapState()
        }
        lastReceivedPixelSize = (width, height)
        let logicalW = max(50, CGFloat(width) / 2.0)
        let logicalH = max(50, CGFloat(height) / 2.0)
        let sizeChanged = abs(interactiveView.remoteLogicalSize.width - logicalW) > 2 ||
                          abs(interactiveView.remoteLogicalSize.height - logicalH) > 2
        interactiveView.remoteLogicalSize = CGSize(width: logicalW, height: logicalH)
        guard hasKnownTopologySpec else { return }

        let recentlyResizedByUser = isLiveResizing || (CFAbsoluteTimeGetCurrent() - lastUserResizeEndedAt < 0.7)
        if (!hasAutoSized || (sizeChanged && !recentlyResizedByUser)), let win = window {
            let wasFirstAutoSize = !hasAutoSized
            hasAutoSized = true
            var targetW = logicalW
            var targetH = logicalH
            isApplyingProgrammaticFrame = true
            if isFloatingPopover, let placement = popoverPlacement {
                let x = placement.parentFrame.minX + placement.relX
                let y = placement.parentFrame.maxY - placement.relY - targetH
                let clamped = Self.clampedPopoverFrame(
                    x: x,
                    y: y,
                    width: targetW,
                    height: targetH,
                    parentFrame: placement.parentFrame,
                    fallbackScreen: win.screen
                )
                win.setFrame(clamped, display: true)
            } else if let visible = (win.screen ?? NSScreen.main)?.visibleFrame {
                let maxW = max(320, visible.width - 40)
                let maxH = max(240, visible.height - 40)
                if targetW > maxW || targetH > maxH {
                    let scale = min(maxW / targetW, maxH / targetH)
                    targetW = floor(targetW * scale)
                    targetH = floor(targetH * scale)
                }
                let clampedX = min(max(win.frame.origin.x, visible.minX + 16), visible.maxX - targetW - 16)
                let clampedY = min(max(win.frame.origin.y, visible.minY + 16), visible.maxY - targetH - 16)
                win.setFrame(NSRect(x: clampedX, y: clampedY, width: targetW, height: targetH), display: true)
            } else {
                win.setContentSize(NSSize(width: targetW, height: targetH))
            }
            isApplyingProgrammaticFrame = false
            if isFloatingPopover {
                // Floating popovers (e.g. WeChat inline sticker suggestions, emoji picker, hover previews,
                // context menus) must NEVER become Key Window or steal focus from the parent window, otherwise
                // macOS deactivates NSTextInputContext and aborts in-progress Chinese IME pinyin composition.
                if NSApp.isActive {
                    win.orderFront(nil)
                }
            } else if wasFirstAutoSize {
                if shouldSuppressFocusSteal?() == true {
                    if NSApp.isActive {
                        win.orderFront(nil)
                    }
                } else {
                    MainPanelCoordinator.shared.markRemoteWindowFocusRequested()
                    if let onFirstNormalWindowShown {
                        onFirstNormalWindowShown(windowID)
                    } else if #available(macOS 14.0, *) {
                        NSApp.activate()
                    } else {
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    win.makeKeyAndOrderFront(nil)
                    if win.firstResponder !== interactiveView {
                        win.makeFirstResponder(interactiveView)
                    }
                }
            } else if NSApp.isActive {
                if !win.isVisible {
                    win.orderFront(nil)
                }
                if win.isKeyWindow && win.firstResponder !== interactiveView {
                    win.makeFirstResponder(interactiveView)
                }
            }
            if wasFirstAutoSize { reportVisibility() }
            if !isFloatingPopover && win.isVisible {
                ensureDetachedBarAttached()
                repositionDetachedBar()
            }
            if wasFirstAutoSize || windowIDChanged {
                armDisplayReadyWatchdog()
            }
        }
    }

    private func isDisplayLayerStillBlank() -> Bool {
        let sbr = renderer.displayLayer.sampleBufferRenderer
        if sbr.status == .failed || sbr.requiresFlushToResumeDecoding {
            return true
        }
        if #available(macOS 14.4, *) {
            return !renderer.displayLayer.isReadyForDisplay
        }
        return false
    }

    private func armDisplayReadyWatchdog() {
        displayReadyWatchdogTask?.cancel()
        displayReadyWatchdogTask = Task { @MainActor [weak self] in
            for delayMs in [350, 500, 800] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !Task.isCancelled, !self.isClosingProgrammatically,
                      self.currentWindowID != 0,
                      let win = self.window, win.isVisible else {
                    return
                }
                if !self.isDisplayLayerStillBlank() {
                    return
                }
                self.renderer.flushAndRequestKeyframe()
            }
        }
    }

    func presentFrame(_ packet: EncodedVideoPacket) {
        syncRemoteFrameSize(windowID: packet.windowID, width: packet.width, height: packet.height)
        renderer.enqueue(packet: packet)
    }

    func applyCursor(kind: String) {
        interactiveView.applyRemoteCursor(kind: kind)
    }

    func setDebugHUDVisible(_ visible: Bool) {
        interactiveView.setDebugHUDVisible(visible)
    }

    func setLink(_ link: SessionLink?) {
        interactiveView.setLink(link)
    }

    func setAudioMuted(_ muted: Bool) {
        currentAudioMuted = muted
        interactiveView.setAudioMuted(muted)
        detachedBarView?.setAudioMuted(muted)
    }

    func setQualityMode(_ mode: StreamQualityMode) {
        currentQualityMode = mode
        interactiveView.setQualityMode(mode)
        detachedBarView?.setQualityMode(mode)
    }

    func setMouseMode(_ mode: SingleWindowMouseMode) {
        currentMouseMode = mode
        interactiveView.setMouseMode(mode)
        detachedBarView?.setMouseMode(mode)
    }

    func setRemoteHostOS(_ os: String) {
        let normalized = os.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        currentRemoteHostOS = normalized
        interactiveView.setRemoteHostOS(normalized)
        detachedBarView?.setRemoteHostOS(normalized)
    }

    func setHostScreenPower(_ state: HostScreenPowerSnapshot) {
        currentHostScreenPower = state
        interactiveView.setHostScreenPower(state)
        detachedBarView?.setHostScreenPower(state)
    }

    func setHostLockState(_ state: HostLockStateSnapshot) {
        currentHostLockState = state
        interactiveView.onRequestHostUnlock = { [weak self] in
            self?.onRequestHostUnlock?()
        }
        interactiveView.onRequestOpenFullDesktop = { [weak self] in
            self?.onRequestOpenFullDesktop?()
        }
        interactiveView.setHostLockState(state)
    }

    func setHostDisplays(_ displays: [HostDisplayOptionSnapshot], selectedWindowID: UInt32) {
        currentHostDisplays = displays
        currentSelectedDisplayWindowID = selectedWindowID
        interactiveView.onSelectHostDisplay = { [weak self] displayWinID in
            self?.onSelectHostDisplay?(displayWinID)
        }
        interactiveView.setHostDisplays(displays, selectedWindowID: selectedWindowID)
        detachedBarView?.setHostDisplays(displays, selectedWindowID: selectedWindowID)
    }

    private func sendWindowsQuickKey(_ action: WindowsQuickKeyAction) {
        let winID = currentWindowID
        guard winID != 0 else { return }
        switch action {
        case .ctrlAltDel:
            // Forward Delete (117) + Ctrl (2) | Alt (4) -> triggers Windows Host Session 0 SendSAS(FALSE)
            bridge.sendKey(windowID: winID, keyCode: 117, isDown: true, isRepeat: false, modifiers: 2 | 4)
            bridge.sendKey(windowID: winID, keyCode: 117, isDown: false, isRepeat: false, modifiers: 2 | 4)
        case .taskManager:
            // Ctrl (2) + Shift (1) + Esc (53)
            bridge.sendKey(windowID: winID, keyCode: 53, isDown: true, isRepeat: false, modifiers: 2 | 1)
            bridge.sendKey(windowID: winID, keyCode: 53, isDown: false, isRepeat: false, modifiers: 2 | 1)
        case .altTab:
            // Alt (4) + Tab (48)
            bridge.sendKey(windowID: winID, keyCode: 48, isDown: true, isRepeat: false, modifiers: 4)
            bridge.sendKey(windowID: winID, keyCode: 48, isDown: false, isRepeat: false, modifiers: 4)
        case .altF4:
            // Alt (4) + F4 (118)
            bridge.sendKey(windowID: winID, keyCode: 118, isDown: true, isRepeat: false, modifiers: 4)
            bridge.sendKey(windowID: winID, keyCode: 118, isDown: false, isRepeat: false, modifiers: 4)
        case .winD:
            // LWin (55) + D (2)
            bridge.sendKey(windowID: winID, keyCode: 55, isDown: true, isRepeat: false, modifiers: 0)
            bridge.sendKey(windowID: winID, keyCode: 2, isDown: true, isRepeat: false, modifiers: 0)
            bridge.sendKey(windowID: winID, keyCode: 2, isDown: false, isRepeat: false, modifiers: 0)
            bridge.sendKey(windowID: winID, keyCode: 55, isDown: false, isRepeat: false, modifiers: 0)
        case .winR:
            // LWin (55) + R (15)
            bridge.sendKey(windowID: winID, keyCode: 55, isDown: true, isRepeat: false, modifiers: 0)
            bridge.sendKey(windowID: winID, keyCode: 15, isDown: true, isRepeat: false, modifiers: 0)
            bridge.sendKey(windowID: winID, keyCode: 15, isDown: false, isRepeat: false, modifiers: 0)
            bridge.sendKey(windowID: winID, keyCode: 55, isDown: false, isRepeat: false, modifiers: 0)
        case .copy:
            // Ctrl (2) + C (8)
            interactiveView.noteRemoteCopyIssued()
            bridge.sendKey(windowID: winID, keyCode: 8, isDown: true, isRepeat: false, modifiers: 2)
            bridge.sendKey(windowID: winID, keyCode: 8, isDown: false, isRepeat: false, modifiers: 2)
        case .paste:
            // Flush local clipboard first (unless a remote copy was just issued and has not arrived locally yet)
            if interactiveView.shouldPushClipboardBeforePaste() {
                onBeforePasteShortcut?()
            }
            bridge.sendKey(windowID: winID, keyCode: 9, isDown: true, isRepeat: false, modifiers: 2)
            bridge.sendKey(windowID: winID, keyCode: 9, isDown: false, isRepeat: false, modifiers: 2)
        case .typeClipboard:
            typeClipboardAsKeystrokes(windowID: winID)
        }
    }

    /// Reads local clipboard plain text and sends it as typed keystrokes/text-commits
    /// (useful for lock screens, UAC prompts, VMs, or password fields that block Cmd+V/Ctrl+V).
    func typeClipboardAsKeystrokes(windowID: UInt32) {
        guard windowID != 0,
              let raw = NSPasteboard.general.string(forType: .string),
              !raw.isEmpty else { return }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        for (idx, line) in lines.enumerated() {
            if !line.isEmpty {
                var start = line.startIndex
                while start < line.endIndex {
                    let end = line.index(start, offsetBy: 128, limitedBy: line.endIndex) ?? line.endIndex
                    bridge.sendTextCommit(windowID: windowID, text: String(line[start..<end]))
                    start = end
                }
            }
            if idx + 1 < lines.count {
                // Return key (CGKeyCode 36)
                bridge.sendKey(windowID: windowID, keyCode: 36, isDown: true, isRepeat: false, modifiers: 0)
                bridge.sendKey(windowID: windowID, keyCode: 36, isDown: false, isRepeat: false, modifiers: 0)
            }
        }
    }

    func deliverDragOutItems(_ items: [DragOutItemDescriptor]) -> Bool {
        interactiveView.deliverDragOutItems(items)
    }
}

@MainActor
final class ProxyInteractiveView: NSView, @preconcurrency NSTextInputClient, NSDraggingSource {
    private let bridge: any ProxyInputSink
    private let renderer: VideoDisplayRenderer
    private let onDebugLog: ((String) -> Void)?
    var onBeforePasteShortcut: (() -> Void)?
    var onToggleAudioMute: (() -> Void)?
    var onSelectQualityMode: ((StreamQualityMode) -> Void)?
    var onSelectMouseMode: ((SingleWindowMouseMode) -> Void)?
    var onRequestHostScreenOff: ((Bool) -> Void)?
    var onToggleDockBar: (() -> Void)?
    var onToggleShortcutCapture: (() -> Void)?
    var onSendWindowsQuickKey: ((WindowsQuickKeyAction) -> Void)?
    var onSelectHostDisplay: ((UInt32) -> Void)?
    private var currentHostDisplays: [HostDisplayOptionSnapshot] = []
    private var currentSelectedDisplayWindowID: UInt32 = MultiWindowCaptureManager.fullDesktopWindowID
    var isHoverBarSuppressed: Bool = false {
        didSet {
            if oldValue != isHoverBarSuppressed {
                setHoverBarOpen(false)
            }
        }
    }
    private let isFullDesktopProxy: Bool
    var remoteWindowID: UInt32 = 0 {
        didSet {
            hoverBar.setFullDesktopMode(MultiWindowCaptureManager.isDesktopWindow(remoteWindowID))
            if oldValue != remoteWindowID { updateHostLockUI() }
        }
    }
    var remoteLogicalSize: CGSize = CGSize(width: 960, height: 680)
    var isFloatingPopover: Bool = false {
        didSet {
            if oldValue != isFloatingPopover {
                updateHostLockUI()
                updateEnhancement()
            }
            if isFloatingPopover {
                updateHoverBar()
                debugHUD.isHidden = true
            } else {
                debugHUD.isHidden = !isDebugHUDEnabled
            }
        }
    }
    private var markedTextStorage = NSAttributedString()
    private var currentRemoteCursor: NSCursor = .arrow
    private var isMouseInside = false
    private var trackingArea: NSTrackingArea?
    private let hoverBar = HoverTitlebarView()
    private let debugHUD = DebugStatsHUDView()
    private let dropOverlay = FileDropOverlayView()
    private var isDebugHUDEnabled = false
    private var debugHUDCustomOrigin: NSPoint?
    private var lastTelemetry: VideoStreamTelemetry?
    var encodedSize: CGSize? {
        lastTelemetry.map { CGSize(width: $0.encodedWidth, height: $0.encodedHeight) }
    }
    private var stillSize: CGSize?
    private var interactionUntil: TimeInterval = 0
    private var waitingForInteractionEnd = false
    private var lastTelemetryIPCAt: CFAbsoluteTime = 0
    var onTelemetrySnapshot: ((VideoStreamTelemetry) -> Void)?
    private var hudIdleTimer: Timer?
    private let hoverHandle = HoverHandleView()
    /// Clicking the handle opens the toolbar at once; resting on it does the same after this delay.
    static let hoverOpenDelay: TimeInterval = 0.2
    static let hoverCloseDelay: TimeInterval = 0.6
    /// How long the toolbar waits for the pointer to come back after a menu closes.
    static let hoverAdjustDelay: TimeInterval = 1.5
    private var hoverTimer: Timer?
    private var hoverRestX: CGFloat = 0
    private var hoverKeepOpenUntil: TimeInterval = 0
    /// A click aimed at the handle may land just after the toolbar opened by itself; don't let it hit a button.
    private var handleClickGuardUntil: TimeInterval = 0
    /// Set after a click on the remote, so a pointer still resting on the handle does not open the toolbar.
    private var hoverBlockedByClick = false
    private var lastHoverSentAt: CFAbsoluteTime = 0
    private var pendingDragOutItems: [DragOutItemDescriptor] = []
    private var activeDraggedOutBlobIDs: [String] = []
    private var lastDragSent: TimeInterval = 0
    private var lastDragEvent: NSEvent?
    private struct TrackedKeyPress {
        let windowID: UInt32
        let wireKeyCode: UInt32
        let modifiers: UInt32
        let hadCommand: Bool
    }

    private var lastClickWindowPoint: NSPoint?
    private var isLocalLeftMouseDown = false
    private var didStartLocalDragOut = false
    private var activeSentKeys: [UInt16: TrackedKeyPress] = [:]
    private var localKeyUpMonitor: Any?
    private var remoteCopy: (changeCount: Int, expiresAt: TimeInterval)?

    func noteRemoteCopyIssued() {
        remoteCopy = (NSPasteboard.general.changeCount, ProcessInfo.processInfo.systemUptime + 2)
    }

    func shouldPushClipboardBeforePaste() -> Bool {
        guard let remoteCopy, ProcessInfo.processInfo.systemUptime < remoteCopy.expiresAt else { return true }
        return NSPasteboard.general.changeCount != remoteCopy.changeCount
    }

    init(bridge: any ProxyInputSink, renderer: VideoDisplayRenderer, isFullDesktopProxy: Bool = false, onDebugLog: ((String) -> Void)? = nil) {
        self.isFullDesktopProxy = isFullDesktopProxy
        self.bridge = bridge
        self.renderer = renderer
        self.onDebugLog = onDebugLog
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        renderer.configureOnMainActor()
        layer?.addSublayer(renderer.displayLayer)

        debugHUD.isHidden = true
        debugHUD.onMoved = { [weak self] origin in
            self?.debugHUDCustomOrigin = origin
        }
        debugHUD.onHoverEnded = { [weak self] in
            guard let self, self.isMouseInside else { return }
            self.currentRemoteCursor.set()
        }
        addSubview(debugHUD)

        dropOverlay.isHidden = true
        addSubview(dropOverlay)
        registerForDraggedTypes([.fileURL])

        renderer.onStillImageChanged = { [weak self] size in
            self?.stillSize = size
            self?.updateEnhancement()
        }
        renderer.onTelemetryUpdated = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastTelemetry = snapshot
                if self.isDebugHUDEnabled && !self.isFloatingPopover {
                    self.debugHUD.update(with: snapshot, isIdle: false)
                }
                if !self.isFloatingPopover {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastTelemetryIPCAt >= 0.75 {
                        self.lastTelemetryIPCAt = now
                        self.onTelemetrySnapshot?(snapshot)
                    }
                }
            }
        }

        hoverHandle.onOpen = { [weak self] in self?.setHoverBarOpen(true) }
        addSubview(hoverHandle)
        hoverBar.onAdjusted = { [weak self] in self?.keepHoverBarOpenAfterAdjusting() }
        hoverBar.isHidden = true
        hoverBar.onCloseClicked = { [weak self] in
            self?.window?.close()
        }
        hoverBar.onCloseRemoteClicked = { [weak self] in
            guard let self, self.remoteWindowID != 0,
                  !MultiWindowCaptureManager.isDesktopWindow(self.remoteWindowID) else { return }
            // Bit 256 (`0x100`) marks an explicit "Close THIS Window" button click (backward-compatible with `8` = Cmd).
            self.bridge.sendKey(windowID: self.remoteWindowID, keyCode: 13 /* W */, isDown: true, isRepeat: false, modifiers: 8 | 256)
            self.bridge.sendKey(windowID: self.remoteWindowID, keyCode: 13 /* W */, isDown: false, isRepeat: false, modifiers: 8 | 256)
        }
        hoverBar.onMuteClicked = { [weak self] in
            self?.onToggleAudioMute?()
        }
        hoverBar.onSelectQualityMode = { [weak self] mode in
            self?.onSelectQualityMode?(mode)
        }
        hoverBar.onSelectMouseMode = { [weak self] mode in
            self?.onSelectMouseMode?(mode)
        }
        hoverBar.onRequestHostScreenOff = { [weak self] screenOff in
            self?.onRequestHostScreenOff?(screenOff)
        }
        hoverBar.onToggleDockClicked = { [weak self] in
            self?.onToggleDockBar?()
        }
        hoverBar.onToggleShortcutCaptureClicked = { [weak self] in
            self?.onToggleShortcutCapture?()
        }
        hoverBar.onSendWindowsQuickKey = { [weak self] action in
            self?.onSendWindowsQuickKey?(action)
        }
        addSubview(hoverBar)
    }

    func updateTitle(_ title: String) {
        hoverBar.setTitle(title)
    }

    func setAudioMuted(_ muted: Bool) {
        hoverBar.setAudioMuted(muted)
    }

    func setQualityMode(_ mode: StreamQualityMode) {
        hoverBar.setQualityMode(mode)
    }

    func setMouseMode(_ mode: SingleWindowMouseMode) {
        hoverBar.setMouseMode(mode)
    }

    private func noteInteraction() {
        interactionUntil = CACurrentMediaTime() + 0.45
        if renderer.enhanceLevel != .off { updateEnhancement() }
    }

    private func updateEnhancement() {
        let remaining = interactionUntil - CACurrentMediaTime()
        let level = VideoEnhanceLevel.resolved(
            stillSize: stillSize, displaySize: convertToBacking(bounds).size,
            interacting: remaining > 0 || inLiveResize || isFloatingPopover || window == nil)
        if level != renderer.enhanceLevel {
            layerUsesCoreImageFilters = level != .off
            renderer.setEnhanceLevel(level)
        }
        if stillSize != nil, remaining > 0, !waitingForInteractionEnd {
            waitingForInteractionEnd = true
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                self?.waitingForInteractionEnd = false
                self?.updateEnhancement()
            }
        }
    }

    func setRemoteHostOS(_ os: String) {
        hoverBar.setRemoteHostOS(os)
    }

    func setHostScreenPower(_ state: HostScreenPowerSnapshot) {
        hoverBar.setHostScreenPower(state)
    }

    func setHostDisplays(_ displays: [HostDisplayOptionSnapshot], selectedWindowID: UInt32) {
        currentHostDisplays = displays
        currentSelectedDisplayWindowID = selectedWindowID
        hoverBar.onSelectHostDisplay = { [weak self] displayWinID in
            self?.onSelectHostDisplay?(displayWinID)
        }
        hoverBar.setHostDisplays(displays, selectedWindowID: selectedWindowID)
    }

    private func handleLocalDisplaySwitchShortcut(_ event: NSEvent) -> Bool {
        guard MultiWindowCaptureManager.isDesktopWindow(remoteWindowID),
              !isFloatingPopover,
              currentHostDisplays.count >= 2,
              !event.isARepeat,
              event.keyCode == 123 || event.keyCode == 124 else {
            return false
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods.contains(.control), mods.contains(.option),
              !mods.contains(.command), !mods.contains(.shift) else {
            return false
        }
        let currentIdx = currentHostDisplays.firstIndex(where: { $0.windowID == currentSelectedDisplayWindowID }) ?? 0
        let count = currentHostDisplays.count
        let nextIdx = event.keyCode == 123 ? (currentIdx - 1 + count) % count : (currentIdx + 1) % count
        let nextID = currentHostDisplays[nextIdx].windowID
        currentSelectedDisplayWindowID = nextID
        hoverBar.setHostDisplays(currentHostDisplays, selectedWindowID: nextID)
        onSelectHostDisplay?(nextID)
        return true
    }

    var onRequestHostUnlock: (() -> Void)?
    var onRequestOpenFullDesktop: (() -> Void)?
    private var lockBannerView: HostLockOverlayBannerView?
    private var desktopNotice: DesktopLockNotice?
    private var failureDismissed = false
    private var lastHostLockState = HostLockStateSnapshot()

    func setHostLockState(_ state: HostLockStateSnapshot) {
        if state.phase != 4 { failureDismissed = false }
        lastHostLockState = state
        updateHostLockUI()
    }

    private func updateHostLockUI() {
        needsLayout = true
        let desktop = isFullDesktopProxy ||
            (remoteWindowID != 0 && MultiWindowCaptureManager.isFullDesktopDisplaySelector(remoteWindowID))
        let state = lastHostLockState
        let presentation = state.presentation(isFullDesktop: desktop, dismissed: failureDismissed)
        lockBannerView?.isHidden = true
        desktopNotice?.isHidden = true
        guard !isFloatingPopover else { return }
        switch presentation {
        case .hidden:
            return
        case .notice(let dismissible):
            if desktopNotice == nil {
                let notice = DesktopLockNotice()
                notice.translatesAutoresizingMaskIntoConstraints = false
                addSubview(notice, positioned: .below, relativeTo: debugHUD)
                NSLayoutConstraint.activate([
                    notice.topAnchor.constraint(equalTo: topAnchor, constant: 42),
                    notice.centerXAnchor.constraint(equalTo: centerXAnchor),
                    notice.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
                    notice.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
                ])
                notice.onDismiss = { [weak self] in
                    self?.failureDismissed = true
                    self?.desktopNotice?.isHidden = true
                }
                desktopNotice = notice
            }
            desktopNotice?.update(state: state, dismissible: dismissible)
            desktopNotice?.isHidden = false
        case .overlay(let retry):
            let banner: HostLockOverlayBannerView
            if let existing = lockBannerView {
                banner = existing
            } else {
                let created = HostLockOverlayBannerView()
                created.translatesAutoresizingMaskIntoConstraints = false
                addSubview(created, positioned: .below, relativeTo: hoverBar)
                NSLayoutConstraint.activate([
                    created.leadingAnchor.constraint(equalTo: leadingAnchor),
                    created.trailingAnchor.constraint(equalTo: trailingAnchor),
                    created.topAnchor.constraint(equalTo: topAnchor),
                    created.bottomAnchor.constraint(equalTo: bottomAnchor),
                ])
                lockBannerView = created
                banner = created
            }
            banner.onRetry = { [weak self] in
                self?.onRequestHostUnlock?()
            }
            banner.onManualUnlock = { [weak self] in self?.onRequestOpenFullDesktop?() }
            banner.update(state: state, retry: retry)
            banner.isHidden = false
        }
    }

    func setSystemShortcutCapture(enabled: Bool, active: Bool, needsPermission: Bool) {
        hoverBar.setSystemShortcutCapture(enabled: enabled, active: active, needsPermission: needsPermission)
    }

    func setLink(_ link: SessionLink?) {
        debugHUD.setLink(link)
    }

    func refreshLocalizedStrings() {
        hoverBar.refreshLocalizedStrings()
        debugHUD.refreshLinkText()
        updateHostLockUI()
        if let snap = lastTelemetry {
            let isIdle = (CFAbsoluteTimeGetCurrent() - snap.updatedAt) >= 0.65
            debugHUD.update(with: snap, isIdle: isIdle)
        }
    }

    func setDebugHUDVisible(_ visible: Bool) {
        isDebugHUDEnabled = visible
        let shouldShow = visible && !isFloatingPopover
        debugHUD.isHidden = !shouldShow
        hudIdleTimer?.invalidate()
        hudIdleTimer = nil
        if shouldShow {
            if let snap = lastTelemetry {
                let isIdle = (CFAbsoluteTimeGetCurrent() - snap.updatedAt) >= 0.65
                debugHUD.update(with: snap, isIdle: isIdle)
            }
            hudIdleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isDebugHUDEnabled, !self.isFloatingPopover, let snap = self.lastTelemetry else { return }
                    if CFAbsoluteTimeGetCurrent() - snap.updatedAt >= 0.65 {
                        self.debugHUD.update(with: snap, isIdle: true)
                    }
                }
            }
        }
    }

    private func updateHoverBar(at point: NSPoint? = nil) {
        guard !isFloatingPopover, !isHoverBarSuppressed else {
            setHoverBarOpen(false)
            return
        }
        // The topmost pixel row reports y == maxY, which NSRect.contains would reject.
        guard let point, bounds.insetBy(dx: 0, dy: -1).contains(point) else {
            hoverBlockedByClick = false
            hoverHandle.isExpanded = false
            if hoverBar.isHidden { cancelHoverTimer() } else { scheduleHoverBar(open: false) }
            return
        }
        let depth = bounds.maxY - point.y
        let offset = abs(point.x - bounds.midX)
        let onHandle = offset <= hoverHandle.frame.width / 2 && depth <= hoverHandle.frame.height
        if !onHandle { hoverBlockedByClick = false }
        hoverHandle.isExpanded = depth <= 80

        if hoverBar.isHidden {
            guard onHandle, !hoverBlockedByClick else {
                cancelHoverTimer()
                return
            }
            // Sliding along the edge restarts the wait, so heading for a remote tab or menu does not open it.
            if hoverTimer == nil || abs(point.x - hoverRestX) > 24 {
                hoverRestX = point.x
                scheduleHoverBar(open: true)
            }
        } else if depth <= bounds.maxY - hoverBar.frame.minY + 24 && offset <= hoverBar.frame.width / 2 + 32 {
            cancelHoverTimer()
        } else if hoverTimer == nil {
            scheduleHoverBar(open: false)
        }
    }

    private func scheduleHoverBar(open: Bool) {
        cancelHoverTimer()
        let delay = open
            ? Self.hoverOpenDelay
            : max(Self.hoverCloseDelay, hoverKeepOpenUntil - ProcessInfo.processInfo.systemUptime)
        // Default run loop mode: the timer is paused while one of the toolbar's menus is open.
        hoverTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverTimer = nil
                if open {
                    // Never pop up in the middle of a remote drag.
                    guard !self.isLocalLeftMouseDown else { return }
                    self.handleClickGuardUntil = ProcessInfo.processInfo.systemUptime + 0.3
                }
                self.setHoverBarOpen(open)
            }
        }
    }

    private func cancelHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private func setHoverBarOpen(_ open: Bool) {
        cancelHoverTimer()
        hoverKeepOpenUntil = 0
        hoverHandle.isHidden = open || isFloatingPopover || isHoverBarSuppressed
        if hoverBar.isHidden == open {
            hoverBar.isHidden = !open
            needsLayout = true
        }
    }

    private func keepHoverBarOpenAfterAdjusting() {
        guard !hoverBar.isHidden, let window else { return }
        cancelHoverTimer()
        hoverKeepOpenUntil = ProcessInfo.processInfo.systemUptime + Self.hoverAdjustDelay
        updateHoverBar(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func dismissHoverBarForRemoteClick() {
        guard !isFloatingPopover, !isHoverBarSuppressed else { return }
        setHoverBarOpen(false)
        hoverBlockedByClick = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit != nil, !hoverBar.isHidden,
              ProcessInfo.processInfo.systemUptime < handleClickGuardUntil,
              hoverHandle.frame.contains(convert(point, from: superview)) else { return hit }
        return hoverBar
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDisplayMetrics()
        if window != nil {
            if localKeyUpMonitor == nil {
                // macOS `NSApplication.sendEvent(_:)` swallows `.keyUp` events whenever `.command` (`⌘`) is held down,
                // never delivering them to `NSWindow.sendEvent` or `NSResponder.keyUp(with:)`. Observing `.keyUp` here
                // ensures `⌘A` / `⌘C` / `⌘V` always send the matching `isDown: false` even while `⌘` remains pressed.
                localKeyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                    guard let self,
                          let win = self.window,
                          (event.window === win || win.isKeyWindow),
                          self.activeSentKeys[event.keyCode] != nil else {
                        return event
                    }
                    self.releaseTrackedKey(rawKeyCode: event.keyCode)
                    return event
                }
            }
        } else {
            if let monitor = localKeyUpMonitor {
                NSEvent.removeMonitor(monitor)
                localKeyUpMonitor = nil
            }
            releaseAllTrackedKeys()
        }
    }

    @discardableResult
    private func releaseTrackedKey(rawKeyCode: UInt16) -> Bool {
        guard let tracked = activeSentKeys.removeValue(forKey: rawKeyCode) else {
            return false
        }
        bridge.sendKey(
            windowID: tracked.windowID,
            keyCode: tracked.wireKeyCode,
            isDown: false,
            isRepeat: false,
            modifiers: tracked.modifiers
        )
        return true
    }

    func releaseAllTrackedKeys() {
        guard !activeSentKeys.isEmpty else { return }
        let keys = Array(activeSentKeys.keys)
        for rawKeyCode in keys {
            releaseTrackedKey(rawKeyCode: rawKeyCode)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func applyRemoteCursor(kind: String) {
        let cursor: NSCursor
        switch kind {
        case "ibeam": cursor = .iBeam
        case "pointing_hand": cursor = .pointingHand
        case "resize_lr": cursor = .resizeLeftRight
        case "resize_ud": cursor = .resizeUpDown
        case "resize_left": cursor = .resizeLeft
        case "resize_right": cursor = .resizeRight
        case "resize_up": cursor = .resizeUp
        case "resize_down": cursor = .resizeDown
        case "open_hand": cursor = .openHand
        case "closed_hand": cursor = .closedHand
        case "crosshair": cursor = .crosshair
        default: cursor = .arrow
        }
        currentRemoteCursor = cursor
        if isMouseInside && !debugHUD.isHoveredOrDragging {
            cursor.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        updateHoverBar(at: convert(event.locationInWindow, from: nil))
        if !debugHUD.isHoveredOrDragging {
            currentRemoteCursor.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        // In full screen the local menu bar slides over the handle and we get an exit although the pointer never left.
        let isFullScreen = window?.styleMask.contains(.fullScreen) == true
        updateHoverBar(at: isFullScreen ? convert(event.locationInWindow, from: nil) : nil)
        NSCursor.arrow.set()
        if remoteWindowID != 0 {
            bridge.sendMouse(windowID: remoteWindowID, x: 0, y: 0, type: 4, modifiers: 0)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isMouseInside && !debugHUD.isHoveredOrDragging {
            currentRemoteCursor.set()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updateDisplayMetrics() {
        renderer.setDisplayRefreshRate(hz: window?.screen?.maximumFramesPerSecond ?? 60)
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDisplayMetrics()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        updateEnhancement()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let scale = window?.backingScaleFactor, scale > 0 {
            renderer.displayLayer.contentsScale = scale
        }
        renderer.displayLayer.frame = backingAlignedRect(bounds, options: .alignAllEdgesNearest)
        CATransaction.commit()
        let handleWidth = min(HoverHandleView.size.width, bounds.width / 2)
        hoverHandle.frame = NSRect(
            x: bounds.midX - handleWidth / 2, y: bounds.maxY - HoverHandleView.size.height,
            width: handleWidth, height: HoverHandleView.size.height)

        updateEnhancement()
        let barWidth = min(max(0, bounds.width - 12), max(396, bounds.width * 0.62), 520)
        let barHeight = HoverTitlebarView.height
        // Hang from the top edge; in full screen leave room for the local menu bar that reveals there.
        let isFullScreen = window?.styleMask.contains(.fullScreen) == true
        var barTop = bounds.height
        if isFullScreen {
            barTop -= max(24, NSApp.mainMenu?.menuBarHeight ?? 0) + 6
            if let notice = desktopNotice, !notice.isHidden { barTop = min(barTop, notice.frame.minY - 6) }
        }
        hoverBar.isFlushWithTop = !isFullScreen
        hoverBar.frame = NSRect(
            x: (bounds.width - barWidth) / 2,
            y: max(0, barTop - barHeight),
            width: barWidth,
            height: barHeight
        )
        let hudSize = NSSize(width: 368, height: 76)
        let hudOrigin = clampedDebugHUDOrigin(debugHUDCustomOrigin ?? NSPoint(x: 10, y: 10), size: hudSize)
        debugHUD.frame = NSRect(origin: hudOrigin, size: hudSize)
        if debugHUDCustomOrigin != nil {
            debugHUDCustomOrigin = hudOrigin
        }
        dropOverlay.frame = bounds
    }

    private func clampedDebugHUDOrigin(_ origin: NSPoint, size: NSSize) -> NSPoint {
        let margin: CGFloat = 10
        let maxX = max(margin, bounds.width - size.width - margin)
        let maxY = max(margin, bounds.height - size.height - margin)
        return NSPoint(
            x: min(max(origin.x, margin), maxX),
            y: min(max(origin.y, margin), maxY)
        )
    }

    // MARK: - NSDraggingDestination (Drag-and-Drop Files/Images into Remote Window)

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isFloatingPopover, remoteWindowID != 0 else { return [] }
        // Never allow a drag-out initiated from this same proxy window to loop back into itself!
        if (sender.draggingSource as? ProxyInteractiveView) === self {
            return []
        }
        let urls = extractRegularFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        dropOverlay.setCount(urls.count, targetTitle: window?.title)
        dropOverlay.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropOverlay.isHidden = true
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        dropOverlay.isHidden = true
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropOverlay.isHidden = true
        guard !isFloatingPopover, remoteWindowID != 0 else { return false }
        if (sender.draggingSource as? ProxyInteractiveView) === self {
            return false
        }
        let urls = extractRegularFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }

        let loc = convert(sender.draggingLocation, from: nil)
        let normX = bounds.width > 0 ? (loc.x / bounds.width) : 0.5
        let normY = bounds.height > 0 ? (1.0 - (loc.y / bounds.height)) : 0.5
        let rx = Float(normX * remoteLogicalSize.width)
        let ry = Float(normY * remoteLogicalSize.height)

        let maxBytes: Int64 = 512 * 1024 * 1024
        var sentCount = 0
        for url in urls {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            if size > maxBytes {
                onDebugLog?(L10n.f("log.proxy_skip_large_file", url.lastPathComponent))
                continue
            }
            bridge.sendFileBlob(windowID: remoteWindowID, x: rx, y: ry, fileURL: url)
            sentCount += 1
        }
        if sentCount > 0 {
            onDebugLog?(L10n.f("log.proxy_sending_files", sentCount))
            return true
        }
        return false
    }

    private func extractRegularFileURLs(from pb: NSPasteboard) -> [URL] {
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            return []
        }
        let fm = FileManager.default
        return urls.filter { url in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    private func remotePoint(from event: NSEvent) -> (Float, Float) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return (0, 0) }
        // AppKit origin is bottom-left; macOS CGEvent / SCWindow origin is top-left.
        // Clamp to [0, 1] so dragging past the Client proxy window edge never leaks onto the Host's own desktop!
        let normX = min(max(local.x / bounds.width, 0.0), 1.0)
        let normY = min(max(1.0 - (local.y / bounds.height), 0.0), 1.0)
        return (Float(normX * remoteLogicalSize.width), Float(normY * remoteLogicalSize.height))
    }

    private func modifierMask(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.shift) { mask |= 1 }
        if flags.contains(.control) { mask |= 2 }
        if flags.contains(.option) { mask |= 4 }
        if flags.contains(.command) { mask |= 8 }
        return mask
    }

    override func mouseMoved(with event: NSEvent) {
        if debugHUD.isHoveredOrDragging {
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        updateHoverBar(at: local)
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastHoverSentAt >= 0.032 else { return }
        lastHoverSentAt = now
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 0, modifiers: modifierMask(event.modifierFlags))
        noteInteraction()
    }

    override func mouseDown(with event: NSEvent) {
        defer { noteInteraction() }
        dismissHoverBarForRemoteClick()
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        lastClickWindowPoint = event.locationInWindow
        isLocalLeftMouseDown = true
        didStartLocalDragOut = false
        pendingDragOutItems.removeAll()
        activeDraggedOutBlobIDs.removeAll()
        lastDragEvent = event
        let (x, y) = remotePoint(from: event)
        onDebugLog?(L10n.f("log.proxy_sent_click", x, y, remoteWindowID))
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: 0, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        isLocalLeftMouseDown = false
        lastDragEvent = nil
        if didStartLocalDragOut {
            didStartLocalDragOut = false
            pendingDragOutItems.removeAll()
            return
        }
        if !pendingDragOutItems.isEmpty {
            let unclaimed = pendingDragOutItems
            pendingDragOutItems.removeAll()
            for item in unclaimed {
                DragOutTransferCoordinator.shared.abandonUnclaimedDragOut(blobID: item.blobID)
            }
        }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: 0, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        defer { noteInteraction() }
        lastDragEvent = event
        if didStartLocalDragOut {
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        // As soon as Host notifies drag-out metadata (or finishes streaming) and cursor reaches the window edge,
        // hand off immediately to a native local macOS NSDraggingSession onto Client Desktop / Finder!
        if !pendingDragOutItems.isEmpty && !bounds.insetBy(dx: 2, dy: 2).contains(local) {
            beginNativeLocalDragOut(with: pendingDragOutItems, event: event)
            return
        }
        guard event.timestamp - lastDragSent >= 1.0 / 120 else { return }
        lastDragSent = event.timestamp
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: 0, modifiers: modifierMask(event.modifierFlags))
    }

    /// Receives drag-out file descriptor(s) from Host as soon as the user begins dragging inside the remote window.
    /// Returns `true` if this view accepted the drag-out (either queued while still inside window or started immediately).
    func deliverDragOutItems(_ descriptors: [DragOutItemDescriptor]) -> Bool {
        guard !descriptors.isEmpty, isLocalLeftMouseDown, !didStartLocalDragOut else {
            return false
        }
        for desc in descriptors where !pendingDragOutItems.contains(where: { $0.blobID == desc.blobID }) {
            pendingDragOutItems.append(desc)
        }
        if let ev = lastDragEvent {
            let local = convert(ev.locationInWindow, from: nil)
            if !bounds.insetBy(dx: 2, dy: 2).contains(local) {
                beginNativeLocalDragOut(with: pendingDragOutItems, event: ev)
            }
        }
        return true
    }

    private func beginNativeLocalDragOut(with descriptors: [DragOutItemDescriptor], event: NSEvent) {
        guard !didStartLocalDragOut, !descriptors.isEmpty else { return }
        let localPt = convert(event.locationInWindow, from: nil)
        var dragItems: [NSDraggingItem] = []
        var claimedIDs: [String] = []
        for (idx, desc) in descriptors.enumerated() {
            if let item = DragOutTransferCoordinator.shared.makeDraggingItem(
                for: desc,
                localPoint: localPt,
                offsetIndex: idx
            ) {
                dragItems.append(item)
                claimedIDs.append(desc.blobID)
            }
        }
        guard !dragItems.isEmpty else { return }

        didStartLocalDragOut = true
        activeDraggedOutBlobIDs = claimedIDs
        pendingDragOutItems.removeAll()

        // Cancel the remote Host-side drag safely: move the remote drag cursor to the non-drop-target top-left
        // titlebar corner `(12, 12)` and send Esc BEFORE releasing `leftMouseUp` 45ms later, so WeChat never
        // treats the release as dropping the file back into the active conversation or opening a file preview!
        if remoteWindowID != 0 {
            let winID = remoteWindowID
            let b = bridge
            b.sendMouse(windowID: winID, x: 12, y: 12, type: 3, button: 0, modifiers: 0)
            b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0)
            b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(45))
                b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0)
                b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0)
                b.sendMouse(windowID: winID, x: 12, y: 12, type: 2, button: 0, clickCount: 0, modifiers: 0)
            }
        }

        onDebugLog?(L10n.f("log.proxy_dragout_ready", dragItems.count))
        let session = beginDraggingSession(with: dragItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // AppKit consumes the final mouseUp inside NSDraggingSession, so reset drag state cleanly here!
        let finishedIDs = activeDraggedOutBlobIDs
        activeDraggedOutBlobIDs.removeAll()
        isLocalLeftMouseDown = false
        didStartLocalDragOut = false
        lastDragEvent = nil
        pendingDragOutItems.removeAll()
        DragOutTransferCoordinator.shared.noteDraggingSessionEnded(blobIDs: finishedIDs, operation: operation)
    }

    override func rightMouseDown(with event: NSEvent) {
        dismissHoverBarForRemoteClick()
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: 1, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: 1, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: 1, modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        dismissHoverBarForRemoteClick()
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: 2, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: 2, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseDragged(with event: NSEvent) {
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: 2, modifiers: modifierMask(event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        defer { noteInteraction() }
        let (x, y) = remotePoint(from: event)
        bridge.sendScroll(
            windowID: remoteWindowID,
            x: x,
            y: y,
            deltaX: Float(event.scrollingDeltaX),
            deltaY: Float(event.scrollingDeltaY),
            isContinuous: event.hasPreciseScrollingDeltas,
            modifiers: modifierMask(event.modifierFlags)
        )
    }

    /// Returns `true` for shortcuts intentionally reserved for the local Dock Proxy window's own menu bar
    /// (`⌘0` Open Main Panel, `⌘H` / `⌥⌘H` Hide, `⌘Q` Quit Proxy App, `⌘M` Minimize).
    /// Note: in Full Desktop mode with system shortcut capture enabled, `FullDesktopSystemShortcutTap`
    /// intercepts `⌘H` / `⌥⌘H` / `⌘Q` / `⌘M` at the HID/session level before AppKit sees them.
    static func isLocalProxyMenuShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevantMods = modifiers.intersection([.shift, .control, .option, .command])
        if relevantMods == .command {
            switch keyCode {
            case 29, // ⌘0 (Open OpenUU Main Panel)
                 4,  // ⌘H (Hide)
                 12, // ⌘Q (Quit Proxy App)
                 46: // ⌘M (Minimize)
                return true
            default:
                return false
            }
        }
        if relevantMods == [.command, .option], keyCode == 4 /* ⌥⌘H (Hide Others) */ {
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Intercept remote Command shortcuts (`⌘C`, `⌘V`, `⌘X`, `⌘A`, `⌘Z`, `⌘W`, `⌘S`, `⌘F`, etc.) directly
        // in `performKeyEquivalent` BEFORE AppKit's menu bar or key-equivalent fallback swallows them.
        // Only the few shortcuts explicitly bound on `DockProxyRunner`'s local menu bar pass through.
        guard event.type == .keyDown,
              remoteWindowID != 0,
              window?.isKeyWindow == true else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if handleLocalDisplaySwitchShortcut(event) {
            return true
        }
        if mods.contains(.command),
           !Self.isLocalProxyMenuShortcut(keyCode: event.keyCode, modifiers: mods) {
            forwardShortcutOrControlKeyDown(event, isShortcut: true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func forwardShortcutOrControlKeyDown(_ event: NSEvent, isShortcut: Bool) {
        let mods = event.modifierFlags
        let wireKey = Self.normalizedRemoteKeyCode(for: event.keyCode, isShortcut: isShortcut)
        if !event.isARepeat && isShortcut && (wireKey == 8 /* C */ || wireKey == 7 /* X */) {
            noteRemoteCopyIssued()
        }
        // Flush local clipboard BEFORE forwarding Cmd+V / Ctrl+V unless a remote copy is still in flight.
        if !event.isARepeat && isShortcut && wireKey == 9 /* V */ && shouldPushClipboardBeforePaste() {
            onBeforePasteShortcut?()
        }
        let mask = modifierMask(mods)
        if let prev = activeSentKeys[event.keyCode],
           !event.isARepeat,
           (prev.windowID != remoteWindowID || prev.wireKeyCode != wireKey || prev.modifiers != mask) {
            releaseTrackedKey(rawKeyCode: event.keyCode)
        }
        activeSentKeys[event.keyCode] = TrackedKeyPress(
            windowID: remoteWindowID,
            wireKeyCode: wireKey,
            modifiers: mask,
            hadCommand: mods.contains(.command)
        )
        bridge.sendKey(
            windowID: remoteWindowID,
            keyCode: wireKey,
            isDown: true,
            isRepeat: event.isARepeat,
            modifiers: mask
        )
    }

    /// Normalizes macOS hardware keyCodes to OpenUU's canonical cross-platform wire keyCodes:
    /// - Numeric keypad Enter (`76`) -> Return (`36`) so Enter, Shift+Enter, and Cmd/Ctrl+Enter work identically everywhere.
    /// - When Cmd/Ctrl is held (`isShortcut`), numeric keypad digits & operators (`+`, `-`, `=`, `/`, `0..9`) map to
    ///   their main-keyboard equivalents so `⌘+`/`⌘-`/`⌘0` zoom and `⌘1..9` tab switching work in browsers/IDEs/WeChat.
    private static func normalizedRemoteKeyCode(for rawKeyCode: UInt16, isShortcut: Bool) -> UInt32 {
        if rawKeyCode == 76 /* kVK_ANSI_KeypadEnter */ {
            return 36 /* kVK_Return */
        }
        if isShortcut {
            switch rawKeyCode {
            case 69, 81: return 24 // Keypad + / = -> = (+)
            case 78: return 27     // Keypad -     -> -
            case 75: return 44     // Keypad /     -> /
            case 65: return 47     // Keypad .     -> .
            case 82: return 29     // Keypad 0     -> 0
            case 83: return 18     // Keypad 1     -> 1
            case 84: return 19     // Keypad 2     -> 2
            case 85: return 20     // Keypad 3     -> 3
            case 86: return 21     // Keypad 4     -> 4
            case 87: return 23     // Keypad 5     -> 5
            case 88: return 22     // Keypad 6     -> 6
            case 89: return 26     // Keypad 7     -> 7
            case 91: return 28     // Keypad 8     -> 8
            case 92: return 25     // Keypad 9     -> 9
            default: break
            }
        }
        return UInt32(rawKeyCode)
    }

    private static let nonTextControlKeyCodes: Set<UInt16> = [
        36,  // Return
        76,  // Keypad Enter
        71,  // Keypad Clear / NumLock
        48,  // Tab
        51,  // Delete (Backspace)
        117, // Forward Delete
        53,  // Escape
        123, 124, 125, 126, // Left, Right, Down, Up
        115, 119, 116, 121, // Home, End, PageUp, PageDown
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1..F12
        105, 107, 113, 106, 64, 79, 80 // F13..F19 (Extended Keyboard)
    ]

    override func keyDown(with event: NSEvent) {
        defer { noteInteraction() }
        if handleLocalDisplaySwitchShortcut(event) {
            return
        }
        let mods = event.modifierFlags
        // Shortcuts (Cmd/Ctrl) and control keys bypass IME and go straight as KeyEvents.
        let isShortcut = mods.contains(.command) || mods.contains(.control)
        let isControlKey = Self.nonTextControlKeyCodes.contains(event.keyCode)
        if isShortcut || (isControlKey && !hasMarkedText()) {
            forwardShortcutOrControlKeyDown(event, isShortcut: isShortcut)
            return
        }
        // Route normal typing through macOS local Chinese/English IME!
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        // Always replay the exact `(windowID, wireKeyCode, modifiers)` sent on `keyDown`, even if the user
        // released `⌘` / `⌃` a few milliseconds BEFORE releasing the letter key (e.g. `⌘A` -> lift `⌘` -> lift `A`).
        // The local monitor or flagsChanged may already have sent the matching release.
        releaseTrackedKey(rawKeyCode: event.keyCode)
    }

    override func flagsChanged(with event: NSEvent) {
        if !event.modifierFlags.contains(.command) && !activeSentKeys.isEmpty {
            let cmdKeys = activeSentKeys.compactMap { $0.value.hadCommand ? $0.key : nil }
            for rawKeyCode in cmdKeys {
                releaseTrackedKey(rawKeyCode: rawKeyCode)
            }
        }
        super.flagsChanged(with: event)
    }

    override func doCommand(by selector: Selector) {
        // Fallback safety net if AppKit's key-binding / IME system dispatches a newline command instead of insertText,
        // and suppress default NSResponder unhandled-command beep.
        guard !hasMarkedText(), remoteWindowID != 0 else { return }
        if selector == #selector(NSResponder.insertNewline(_:)) ||
           selector == #selector(NSResponder.insertLineBreak(_:)) ||
           selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            let mods = NSApp.currentEvent.map { modifierMask($0.modifierFlags) } ?? 0
            bridge.sendKey(windowID: remoteWindowID, keyCode: 36, isDown: true, isRepeat: false, modifiers: mods)
            bridge.sendKey(windowID: remoteWindowID, keyCode: 36, isDown: false, isRepeat: false, modifiers: mods)
        }
    }

    // MARK: - NSTextInputClient (Native Local Chinese IME Support)

    func insertText(_ string: Any, replacementRange: NSRange) {
        markedTextStorage = NSAttributedString()
        let text: String
        if let str = string as? String {
            text = str
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }
        if !text.isEmpty {
            bridge.sendTextCommit(windowID: remoteWindowID, text: text)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedTextStorage = attr
        } else if let str = string as? String {
            markedTextStorage = NSAttributedString(string: str)
        }
    }

    func unmarkText() {
        markedTextStorage = NSAttributedString()
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        markedTextStorage.length > 0 ? NSRange(location: 0, length: markedTextStorage.length) : NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { markedTextStorage.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    /// Hides macOS 14+ (`Sonoma`/`Sequoia`/`Tahoe`) `CursorUIViewService`'s round floating input-source / CapsLock
    /// pill (`中`/`A`/`⇪`) over remote windows while keeping the normal Chinese Pinyin candidate bar intact.
    func preferredTextAccessoryPlacement() -> NSTextCursorAccessoryPlacement { .invisible }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window else { return .zero }
        if let clickPt = lastClickWindowPoint {
            let screenPt = win.convertPoint(toScreen: clickPt)
            let rect = NSRect(x: screenPt.x, y: max(win.frame.minY + 8, screenPt.y - 18), width: 1, height: 18)
            if !rect.intersection(win.frame).isEmpty {
                return rect
            }
        }
        let mouseScreen = NSEvent.mouseLocation
        return NSRect(x: mouseScreen.x, y: mouseScreen.y, width: 1, height: 18).intersection(win.frame).isEmpty
            ? NSRect(x: win.frame.midX, y: win.frame.minY + 40, width: 1, height: 18)
            : NSRect(x: mouseScreen.x, y: mouseScreen.y, width: 1, height: 18)
    }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}

/// Entry to the toolbar at the top center: a slim grip that grows into a labeled tab as the pointer approaches.
/// Only left clicks are taken; right clicks and scrolling continue up the responder chain to the remote.
@MainActor
final class HoverHandleView: NSView {
    static let size = NSSize(width: 120, height: 14)
    var onOpen: (() -> Void)?
    var isExpanded = false {
        didSet { if oldValue != isExpanded { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let pill = isExpanded ? bounds : NSRect(x: bounds.midX - 28, y: bounds.maxY - 5, width: 56, height: 5)
        let radius: CGFloat = isExpanded ? 7 : 2.5
        // Extend past the top so only the bottom corners look rounded.
        let shape = NSRect(x: pill.minX + 0.5, y: pill.minY + 0.5, width: pill.width - 1, height: pill.height + radius)
        let path = NSBezierPath(roundedRect: shape, xRadius: radius, yRadius: radius)
        NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: isExpanded ? 0.97 : 0.6).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(isExpanded ? 0.3 : 0.55).setStroke()
        path.stroke()
        guard isExpanded else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        for (name, x) in [("slider.horizontal.3", bounds.midX - 9), ("chevron.down", bounds.midX + 9)] {
            guard let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { continue }
            icon.draw(in: NSRect(x: x - icon.size.width / 2, y: bounds.midY - icon.size.height / 2,
                                 width: icon.size.width, height: icon.size.height))
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { onOpen?() }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { L10n.t("proxy.open_bar_a11y") }
    override func accessibilityPerformPress() -> Bool {
        onOpen?()
        return true
    }
}

/// Borderless toolbar button with hover / pressed feedback.
@MainActor
private final class HoverBarButton: NSButton {
    static let plainFill = NSColor.white.withAlphaComponent(0)
    static let menuFill = NSColor.white.withAlphaComponent(0.12)
    static let exitFill = NSColor(srgbRed: 0.78, green: 0.16, blue: 0.15, alpha: 1)

    var fill = HoverBarButton.plainFill { didSet { refreshFill() } }
    private var isHovered = false { didSet { refreshFill() } }
    private var isPressed = false { didSet { refreshFill() } }
    private var hoverArea: NSTrackingArea?

    private func refreshFill() {
        let lift: CGFloat = isPressed ? 0.26 : (isHovered ? 0.14 : 0)
        layer?.backgroundColor = (fill.blended(withFraction: lift, of: .white) ?? fill).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    // Take the first click even when the window is inactive.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        super.mouseDown(with: event) // returns once the button is released
        isPressed = false
    }
}

/// Dark toolbar opened from the handle at the top edge of a proxy window.
/// The background is nearly opaque on purpose: vibrancy turns light gray over bright remote content and washes out the controls.
/// Dragging an empty area moves the window; includes buttons to close the remote window (Cmd+W) or close the local proxy window.
@MainActor
final class HoverTitlebarView: NSView {
    static let height: CGFloat = 36
    static let buttonInset: CGFloat = 5
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeRemoteButton = HoverBarButton()
    private let windowsKeysButton = HoverBarButton()
    private let displayButton = HoverBarButton()
    private let shortcutCaptureButton = HoverBarButton()
    private let mouseModeButton = HoverBarButton()
    private let dockToggleButton = HoverBarButton()
    private let qualityButton = HoverBarButton()
    private let hostScreenButton = HoverBarButton()
    private let muteButton = HoverBarButton()
    private let closeButton = HoverBarButton()
    weak var dragTargetWindow: NSWindow?
    /// Fired after a setting was changed or its menu was closed.
    var onAdjusted: (() -> Void)?
    var onCloseClicked: (() -> Void)?
    var onCloseRemoteClicked: (() -> Void)?
    var onMuteClicked: (() -> Void)?
    var onSelectQualityMode: ((StreamQualityMode) -> Void)?
    var onSelectMouseMode: ((SingleWindowMouseMode) -> Void)?
    var onRequestHostScreenOff: ((Bool) -> Void)?
    var onToggleDockClicked: (() -> Void)?
    var onToggleShortcutCaptureClicked: (() -> Void)?
    var onSendWindowsQuickKey: ((WindowsQuickKeyAction) -> Void)?

    init() {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 0.97).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        let actions: [(HoverBarButton, Selector)] = [
            (closeRemoteButton, #selector(handleCloseRemote)),
            (windowsKeysButton, #selector(handleWindowsKeysMenu)),
            (displayButton, #selector(handleDisplayMenu)),
            (shortcutCaptureButton, #selector(handleToggleShortcutCapture)),
            (mouseModeButton, #selector(handleToggleMouseMode)),
            (dockToggleButton, #selector(handleToggleDock)),
            (qualityButton, #selector(handleQualityMenu)),
            (hostScreenButton, #selector(handleHostScreenClicked)),
            (muteButton, #selector(handleMute)),
            (closeButton, #selector(handleClose)),
        ]
        for (button, action) in actions {
            button.title = ""
            button.bezelStyle = .inline
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.imageHugsTitle = true
            button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            button.contentTintColor = .labelColor
            button.wantsLayer = true
            button.layer?.cornerRadius = 7
            button.refusesFirstResponder = true
            button.target = self
            button.action = action
            addSubview(button)
        }
        for button in [windowsKeysButton, displayButton, qualityButton] {
            button.fill = HoverBarButton.menuFill
        }
        closeRemoteButton.contentTintColor = .systemRed
        for button in [windowsKeysButton, displayButton, shortcutCaptureButton, hostScreenButton] {
            button.isHidden = true
        }
        refreshLocalizedStrings()
    }

    /// Square top corners while the bar hangs from the window's top edge.
    var isFlushWithTop = false {
        didSet {
            guard oldValue != isFlushWithTop else { return }
            let bottom: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            layer?.maskedCorners = isFlushWithTop ? bottom : bottom.union([.layerMinXMaxYCorner, .layerMaxXMaxYCorner])
        }
    }

    private var currentMuted = false
    private var currentQualityMode: StreamQualityMode = .auto
    private var currentMouseMode: SingleWindowMouseMode = .full
    private var currentIsDesktop = false
    private var currentRemoteHostOS = ""
    private var currentHostScreenPower = HostScreenPowerSnapshot()
    private var currentHostLockState = HostLockStateSnapshot()
    var onRequestHostUnlock: (() -> Void)?
    var onSelectHostDisplay: ((UInt32) -> Void)?
    private var currentHostDisplays: [HostDisplayOptionSnapshot] = []
    private var currentSelectedDisplayWindowID: UInt32 = MultiWindowCaptureManager.fullDesktopWindowID
    private var currentDetached = false
    private var currentShortcutEnabled = true
    private var currentShortcutActive = false
    private var currentShortcutNeedsPerm = false

    func refreshLocalizedStrings() {
        closeRemoteButton.title = L10n.t("proxy.close_remote")
        closeRemoteButton.image = NSImage(systemSymbolName: "rectangle.badge.xmark", accessibilityDescription: L10n.t("proxy.close_remote_a11y"))
        closeRemoteButton.toolTip = L10n.t("proxy.close_remote_tip")
        let keysCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        windowsKeysButton.title = " " + L10n.t("proxy.win_keys_btn") + " ▾"
        windowsKeysButton.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: L10n.t("proxy.win_keys_a11y"))?.withSymbolConfiguration(keysCfg)
        windowsKeysButton.toolTip = L10n.t("proxy.win_keys_tip")
        displayButton.title = " " + L10n.t("proxy.display_btn") + " ▾"
        displayButton.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: L10n.t("proxy.display_btn_a11y"))?.withSymbolConfiguration(keysCfg)
        displayButton.toolTip = L10n.t("proxy.display_btn_tip")
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("proxy.close_stream_a11y"))
        setDetached(currentDetached)
        setAudioMuted(currentMuted)
        setQualityMode(currentQualityMode)
        setMouseMode(currentMouseMode)
        setHostScreenPower(currentHostScreenPower)
        setFullDesktopMode(currentIsDesktop)
        setSystemShortcutCapture(enabled: currentShortcutEnabled, active: currentShortcutActive, needsPermission: currentShortcutNeedsPerm)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ title: String) {
        titleLabel.stringValue = title
        titleLabel.toolTip = title
    }

    func setDetached(_ detached: Bool) {
        currentDetached = detached
        let symName = detached ? "chevron.down.2" : "chevron.up.2"
        let a11y = detached ? L10n.t("proxy.dock_bar_inside_a11y") : L10n.t("proxy.dock_bar_above_a11y")
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        dockToggleButton.image = NSImage(systemSymbolName: symName, accessibilityDescription: a11y)?.withSymbolConfiguration(cfg)
        dockToggleButton.toolTip = detached ? L10n.t("proxy.dock_bar_inside_tip") : L10n.t("proxy.dock_bar_above_tip")
    }

    func setAudioMuted(_ muted: Bool) {
        currentMuted = muted
        muteButton.image = NSImage(
            systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            accessibilityDescription: muted ? L10n.t("proxy.audio_unmute_a11y") : L10n.t("proxy.audio_mute_a11y")
        )
        muteButton.contentTintColor = muted ? .systemOrange : .labelColor
        muteButton.toolTip = muted ? L10n.t("proxy.audio_off_tip") : L10n.t("proxy.audio_on_tip")
    }

    func setMouseMode(_ mode: SingleWindowMouseMode) {
        currentMouseMode = mode
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        if mode == .full {
            let img = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: L10n.t("proxy.mouse_mode_full_a11y"))
                ?? NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: L10n.t("proxy.mouse_mode_full_a11y"))
            mouseModeButton.image = img?.withSymbolConfiguration(cfg)
            mouseModeButton.contentTintColor = .systemTeal
            mouseModeButton.toolTip = L10n.t("proxy.mouse_mode_full_tip")
        } else {
            let img = NSImage(systemSymbolName: "cursorarrow.click", accessibilityDescription: L10n.t("proxy.mouse_mode_silent_a11y"))
                ?? NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: L10n.t("proxy.mouse_mode_silent_a11y"))
            mouseModeButton.image = img?.withSymbolConfiguration(cfg)
            mouseModeButton.contentTintColor = .secondaryLabelColor
            mouseModeButton.toolTip = L10n.t("proxy.mouse_mode_silent_tip")
        }
    }

    func setQualityMode(_ mode: StreamQualityMode) {
        currentQualityMode = mode
        let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        qualityButton.image = NSImage(
            systemSymbolName: "slider.horizontal.3",
            accessibilityDescription: L10n.t("proxy.quality_btn_a11y")
        )?.withSymbolConfiguration(cfg)
        qualityButton.title = " " + mode.shortLabel + " ▾"
        qualityButton.toolTip = L10n.f("proxy.quality_btn_tip", mode.shortLabel, mode.detailLabel)
        needsLayout = true
    }

    func setSystemShortcutCapture(enabled: Bool, active: Bool, needsPermission: Bool) {
        currentShortcutEnabled = enabled
        currentShortcutActive = active
        currentShortcutNeedsPerm = needsPermission
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        if active {
            shortcutCaptureButton.image = NSImage(systemSymbolName: "command.square.fill", accessibilityDescription: L10n.t("proxy.shortcut_capture_on_a11y"))?.withSymbolConfiguration(cfg)
            shortcutCaptureButton.contentTintColor = .systemGreen
            shortcutCaptureButton.toolTip = L10n.t("proxy.shortcut_capture_on_tip")
        } else if enabled && needsPermission {
            shortcutCaptureButton.image = NSImage(systemSymbolName: "command.square", accessibilityDescription: L10n.t("proxy.shortcut_capture_perm_a11y"))?.withSymbolConfiguration(cfg)
            shortcutCaptureButton.contentTintColor = .systemOrange
            shortcutCaptureButton.toolTip = L10n.t("proxy.shortcut_capture_perm_tip")
        } else {
            shortcutCaptureButton.image = NSImage(systemSymbolName: "command.square", accessibilityDescription: L10n.t("proxy.shortcut_capture_off_a11y"))?.withSymbolConfiguration(cfg)
            shortcutCaptureButton.contentTintColor = .secondaryLabelColor
            shortcutCaptureButton.toolTip = L10n.t("proxy.shortcut_capture_off_tip")
        }
    }

    func setRemoteHostOS(_ os: String) {
        currentRemoteHostOS = os
        windowsKeysButton.isHidden = !(currentIsDesktop && currentRemoteHostOS == "windows")
        updateHostScreenButtonVisuals()
        needsLayout = true
    }

    func setHostScreenPower(_ state: HostScreenPowerSnapshot) {
        currentHostScreenPower = state
        updateHostScreenButtonVisuals()
        needsLayout = true
    }

    private func updateHostScreenButtonVisuals() {
        let isAndroidHost = currentRemoteHostOS == "android"
        let show = isAndroidHost && currentHostScreenPower.supported
        hostScreenButton.isHidden = !show
        guard show else { return }
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        if currentHostScreenPower.screenOffActive {
            hostScreenButton.image = (
                NSImage(systemSymbolName: "iphone.slash", accessibilityDescription: L10n.t("proxy.phone_screen_wake_tip"))
                    ?? NSImage(systemSymbolName: "moon.fill", accessibilityDescription: L10n.t("proxy.phone_screen_wake_tip"))
            )?.withSymbolConfiguration(cfg)
            hostScreenButton.contentTintColor = .systemOrange
            hostScreenButton.alphaValue = 1.0
            hostScreenButton.toolTip = L10n.t("proxy.phone_screen_wake_tip")
        } else if !currentHostScreenPower.physicalLan {
            hostScreenButton.image = (
                NSImage(systemSymbolName: "iphone.slash", accessibilityDescription: L10n.t("proxy.phone_screen_off_lan_only_tip"))
                    ?? NSImage(systemSymbolName: "moon", accessibilityDescription: L10n.t("proxy.phone_screen_off_lan_only_tip"))
            )?.withSymbolConfiguration(cfg)
            hostScreenButton.contentTintColor = .secondaryLabelColor
            hostScreenButton.alphaValue = 0.65
            hostScreenButton.toolTip = L10n.t("proxy.phone_screen_off_lan_only_tip")
        } else if !currentHostScreenPower.allowedByHost {
            hostScreenButton.image = (
                NSImage(systemSymbolName: "iphone", accessibilityDescription: L10n.t("proxy.phone_screen_off_disabled_host_tip"))
                    ?? NSImage(systemSymbolName: "moon", accessibilityDescription: L10n.t("proxy.phone_screen_off_disabled_host_tip"))
            )?.withSymbolConfiguration(cfg)
            hostScreenButton.contentTintColor = .secondaryLabelColor
            hostScreenButton.alphaValue = 0.65
            hostScreenButton.toolTip = L10n.t("proxy.phone_screen_off_disabled_host_tip")
        } else {
            hostScreenButton.image = (
                NSImage(systemSymbolName: "iphone", accessibilityDescription: L10n.t("proxy.phone_screen_off_tip"))
                    ?? NSImage(systemSymbolName: "moon", accessibilityDescription: L10n.t("proxy.phone_screen_off_tip"))
            )?.withSymbolConfiguration(cfg)
            hostScreenButton.contentTintColor = .labelColor
            hostScreenButton.alphaValue = 1.0
            hostScreenButton.toolTip = L10n.t("proxy.phone_screen_off_tip")
        }
    }

    func setHostDisplays(_ displays: [HostDisplayOptionSnapshot], selectedWindowID: UInt32) {
        currentHostDisplays = displays
        currentSelectedDisplayWindowID = selectedWindowID
        displayButton.isHidden = !(currentIsDesktop && currentHostDisplays.count >= 2)
        needsLayout = true
    }

    func setFullDesktopMode(_ isDesktop: Bool) {
        currentIsDesktop = isDesktop
        closeRemoteButton.isHidden = isDesktop
        windowsKeysButton.isHidden = !(isDesktop && currentRemoteHostOS == "windows")
        displayButton.isHidden = !(isDesktop && currentHostDisplays.count >= 2)
        shortcutCaptureButton.isHidden = !isDesktop
        mouseModeButton.isHidden = isDesktop
        closeButton.title = isDesktop ? L10n.t("proxy.exit_remote") : L10n.t("proxy.close_stream")
        closeButton.toolTip = isDesktop
            ? L10n.t("proxy.exit_remote_tip")
            : L10n.t("proxy.close_stream_tip")
        closeButton.fill = isDesktop ? HoverBarButton.exitFill : HoverBarButton.plainFill
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let leading = [closeRemoteButton, windowsKeysButton].first { !$0.isHidden }
        let trailing = [shortcutCaptureButton, mouseModeButton, dockToggleButton, displayButton,
                        qualityButton, hostScreenButton, muteButton, closeButton].filter { !$0.isHidden }
        let buttons = [leading].compactMap { $0 } + trailing.reversed()
        let gap: CGFloat = 3
        let available = max(0, bounds.width - 12 - gap * CGFloat(buttons.count - 1))
        let side = min(28, floor(available / CGFloat(buttons.count)))
        var remaining = available - side * CGFloat(buttons.count)
        var left: CGFloat = 6
        var right = bounds.width - 6
        // Reserve a hit target for every action before allocating space for captions.
        for button in buttons {
            let caption = ceil(button.attributedTitle.size().width) + 6
            let showCaption = !button.title.isEmpty && remaining >= caption
            let width = side + (showCaption ? caption : 0)
            remaining -= width - side
            let position: NSControl.ImagePosition = showCaption ? .imageLeading : .imageOnly
            if button.imagePosition != position { button.imagePosition = position }
            if button === leading {
                button.frame = NSRect(x: left, y: Self.buttonInset, width: width, height: bounds.height - Self.buttonInset * 2)
                left += width + gap
            } else {
                right -= width
                button.frame = NSRect(x: right, y: Self.buttonInset, width: width, height: bounds.height - Self.buttonInset * 2)
                right -= gap
            }
        }
        let titleWidth = max(0, right - left - 10)
        titleLabel.isHidden = titleWidth < 42
        titleLabel.frame = NSRect(x: left + 5, y: 10, width: titleWidth, height: 16)
    }

    override func mouseDown(with event: NSEvent) {
        guard let targetWin = dragTargetWindow, targetWin !== self.window else {
            window?.performDrag(with: event)
            return
        }
        let startMouse = NSEvent.mouseLocation
        let startOrigin = targetWin.frame.origin
        self.window?.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 60.0, mode: .eventTracking) { trackEvent, stop in
            guard let trackEvent else {
                stop.pointee = true
                return
            }
            if trackEvent.type == .leftMouseUp {
                stop.pointee = true
                return
            }
            let cur = NSEvent.mouseLocation
            let newOrigin = NSPoint(
                x: startOrigin.x + (cur.x - startMouse.x),
                y: startOrigin.y + (cur.y - startMouse.y)
            )
            targetWin.setFrameOrigin(newOrigin)
        }
    }

    private func popUp(_ menu: NSMenu, below button: NSButton) {
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: button)
        onAdjusted?()
    }

    @objc private func handleClose() {
        onCloseClicked?()
    }

    @objc private func handleCloseRemote() {
        onCloseRemoteClicked?()
    }

    @objc private func handleMute() {
        onMuteClicked?()
        onAdjusted?()
    }

    @objc private func handleDisplayMenu() {
        guard currentHostDisplays.count >= 2 else { return }
        let menu = NSMenu()
        for display in currentHostDisplays {
            let roleTag: String
            switch display.locationHint {
            case "主屏": roleTag = L10n.t("display.primary")
            case "副屏": roleTag = L10n.t("display.secondary")
            default: roleTag = display.locationHint
            }
            let title = roleTag.isEmpty ? display.title : "\(display.title)  [\(roleTag)]"
            let item = NSMenuItem(
                title: title,
                action: #selector(handleDisplayMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = Int(display.windowID)
            item.state = (display.windowID == currentSelectedDisplayWindowID) ? .on : .off
            menu.addItem(item)
        }
        popUp(menu, below: displayButton)
    }

    @objc private func handleDisplayMenuItem(_ sender: NSMenuItem) {
        let winID = UInt32(sender.tag)
        currentSelectedDisplayWindowID = winID
        onSelectHostDisplay?(winID)
    }

    @objc private func handleQualityMenu() {
        let menu = NSMenu()
        for mode in StreamQualityMode.allCases {
            let item = NSMenuItem(
                title: "\(mode.shortLabel)  —  \(mode.detailLabel)",
                action: #selector(handleQualityMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = Int(mode.rawValue)
            item.state = (mode == currentQualityMode) ? .on : .off
            menu.addItem(item)
        }
        popUp(menu, below: qualityButton)
    }

    @objc private func handleQualityMenuItem(_ sender: NSMenuItem) {
        if let mode = StreamQualityMode(rawValue: UInt32(max(0, sender.tag))) {
            onSelectQualityMode?(mode)
        }
    }

    @objc private func handleHostScreenClicked() {
        if currentHostScreenPower.screenOffActive {
            onRequestHostScreenOff?(false)
            onAdjusted?()
            return
        }
        if !currentHostScreenPower.physicalLan || !currentHostScreenPower.allowedByHost {
            let reason = !currentHostScreenPower.physicalLan
                ? L10n.t("proxy.phone_screen_off_lan_only_tip")
                : L10n.t("proxy.phone_screen_off_disabled_host_tip")
            let menu = NSMenu()
            let item = NSMenuItem(title: reason, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            popUp(menu, below: hostScreenButton)
            return
        }
        onRequestHostScreenOff?(true)
        onAdjusted?()
    }

    @objc private func handleToggleDock() {
        onToggleDockClicked?()
    }

    @objc private func handleToggleShortcutCapture() {
        onToggleShortcutCaptureClicked?()
        onAdjusted?()
    }

    @objc private func handleToggleMouseMode() {
        let next: SingleWindowMouseMode = (currentMouseMode == .full) ? .silent : .full
        setMouseMode(next)
        onSelectMouseMode?(next)
        onAdjusted?()
    }

    @objc private func handleWindowsKeysMenu() {
        let menu = NSMenu()
        func addItem(_ title: String, symbol: String, action: WindowsQuickKeyAction) {
            let item = NSMenuItem(title: title, action: #selector(handleQuickKeyItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.rawValue
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            menu.addItem(item)
        }

        addItem("Ctrl + Alt + Del  (\(L10n.t("proxy.win_key_cad")))", symbol: "lock.shield", action: .ctrlAltDel)
        menu.addItem(.separator())
        addItem("Ctrl + Shift + Esc  (\(L10n.t("proxy.win_key_taskmgr")))", symbol: "gauge.with.dots.needle.67percent", action: .taskManager)
        addItem("Alt + Tab  (\(L10n.t("proxy.win_key_alttab")))", symbol: "rectangle.on.rectangle", action: .altTab)
        addItem("Alt + F4  (\(L10n.t("proxy.win_key_altf4")))", symbol: "xmark.square", action: .altF4)
        addItem("Win + D  (\(L10n.t("proxy.win_key_wind")))", symbol: "menubar.dock.rectangle", action: .winD)
        addItem("Win + R  (\(L10n.t("proxy.win_key_winr")))", symbol: "terminal", action: .winR)
        menu.addItem(.separator())
        addItem("Ctrl + C  (\(L10n.t("proxy.win_key_copy")))", symbol: "doc.on.doc", action: .copy)
        addItem("Ctrl + V  (\(L10n.t("proxy.win_key_paste")))", symbol: "doc.on.clipboard", action: .paste)
        addItem(L10n.t("proxy.win_key_type_clipboard"), symbol: "keyboard", action: .typeClipboard)

        popUp(menu, below: windowsKeysButton)
    }

    @objc private func handleQuickKeyItem(_ sender: NSMenuItem) {
        if let action = WindowsQuickKeyAction(rawValue: sender.tag) {
            onSendWindowsQuickKey?(action)
        }
    }
}

/// Draggable translucent debug HUD (defaults to the bottom-left corner of the remote proxy window).
/// Displays live FPS, bitrate, actual H.264 encoded resolution & dynamic scale factor (e.g. 2.0x Retina vs 1.25x Motion Boost),
/// hardware VTDecompressionSession decode latency, and burst frame skip stats.
@MainActor
private final class DebugStatsHUDView: NSView {
    private let textLabel = NSTextField(labelWithString: L10n.t("proxy.hud_waiting"))
    private var link: SessionLink?
    private var statsText = L10n.t("proxy.hud_waiting")
    private var trackingArea: NSTrackingArea?
    private var dragStartMouseInSuperview: NSPoint?
    private var dragStartOrigin: NSPoint = .zero
    private(set) var isHovered = false
    private(set) var isDragging = false

    var isHoveredOrDragging: Bool { isHovered || isDragging }
    var onMoved: ((NSPoint) -> Void)?
    var onHoverEnded: (() -> Void)?

    override var isHidden: Bool {
        didSet {
            if isHidden {
                isHovered = false
                isDragging = false
                dragStartMouseInSuperview = nil
            }
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        textLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        textLabel.textColor = NSColor(calibratedRed: 0.45, green: 0.98, blue: 0.65, alpha: 1.0)
        textLabel.maximumNumberOfLines = 4
        textLabel.lineBreakMode = .byTruncatingTail
        addSubview(textLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        (isDragging ? NSCursor.closedHand : NSCursor.openHand).set()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isDragging {
            onHoverEnded?()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        (isDragging ? NSCursor.closedHand : NSCursor.openHand).set()
    }

    override func mouseDown(with event: NSEvent) {
        guard let superview else { return }
        isDragging = true
        dragStartMouseInSuperview = superview.convert(event.locationInWindow, from: nil)
        dragStartOrigin = frame.origin
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let superview, let startMouse = dragStartMouseInSuperview else { return }
        let current = superview.convert(event.locationInWindow, from: nil)
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y
        let margin: CGFloat = 10
        let maxX = max(margin, superview.bounds.width - frame.width - margin)
        let maxY = max(margin, superview.bounds.height - frame.height - margin)
        let nextOrigin = NSPoint(
            x: min(max(dragStartOrigin.x + dx, margin), maxX),
            y: min(max(dragStartOrigin.y + dy, margin), maxY)
        )
        frame.origin = nextOrigin
        onMoved?(nextOrigin)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        dragStartMouseInSuperview = nil
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            isHovered = true
            NSCursor.openHand.set()
        } else {
            isHovered = false
            onHoverEnded?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    override func layout() {
        super.layout()
        textLabel.frame = bounds.insetBy(dx: 8, dy: 6)
    }

    func update(with s: VideoStreamTelemetry, isIdle: Bool) {
        let fpsText = isIdle ? L10n.t("proxy.hud_fps_idle") : L10n.f("proxy.hud_fps_active", s.fps, s.hostFPS)
        let bitrateText = isIdle ? "0.00 Mbps" : String(format: "%.2f Mbps", s.bitrateMbps)
        let gapText = isIdle ? L10n.t("proxy.hud_gap_idle") : L10n.f("proxy.hud_gap_active", s.maxGapMs)
        let scaleMode = s.scaleRatio < 1.65 ? L10n.t("proxy.hud_scale_boost") : L10n.t("proxy.hud_scale_retina")
        let line1 = "● \(fpsText) | \(bitrateText) | \(gapText)"
        let line2 = L10n.f(
            "proxy.hud_line2",
            s.codecName,
            s.encodedWidth,
            s.encodedHeight,
            s.scaleRatio,
            scaleMode,
            s.avgDecodeMs
        )
        let frameKB = max(1, s.lastFrameBytes / 1024)
        let frameKind = s.isLastKeyframe ? "IDR" : "P"
        let line3 = L10n.f(
            "proxy.hud_line3",
            s.logicalWidth,
            s.logicalHeight,
            frameKB,
            frameKind
        )
        statsText = "\(line1)\n\(line2)\n\(line3)"
        render()
    }

    func setLink(_ link: SessionLink?) {
        self.link = link
        render()
    }

    func refreshLinkText() {
        render()
    }

    private func render() {
        guard let link else {
            textLabel.stringValue = statsText
            return
        }
        textLabel.stringValue = "\(statsText)\n" + L10n.f("proxy.hud_link", link.badge)
    }
}

/// Translucent drop-zone overlay shown while dragging files/images over a remote proxy window.
@MainActor
private final class FileDropOverlayView: NSView {
    private let pill = NSVisualEffectView()
    private let label = NSTextField(labelWithString: L10n.t("proxy.drop_default"))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.14).cgColor
        layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.85).cgColor
        layer?.borderWidth = 2.5
        layer?.cornerRadius = 10

        pill.material = .hudWindow
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 14
        pill.layer?.masksToBounds = true
        addSubview(pill)

        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        pill.addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCount(_ count: Int, targetTitle: String? = nil) {
        let trimmed = (targetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDesc: String
        if trimmed.isEmpty {
            targetDesc = L10n.t("proxy.drop_target_fallback")
        } else {
            targetDesc = L10n.current == .en ? "\"\(trimmed)\"" : "「\(trimmed)」"
        }
        label.stringValue = count > 1 ? L10n.f("proxy.drop_multi", count, targetDesc) : L10n.f("proxy.drop_single", targetDesc)
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let fittingW = ceil(label.intrinsicContentSize.width) + 32
        let pw: CGFloat = min(max(220, fittingW), max(220, bounds.width - 40))
        let ph: CGFloat = 42
        pill.frame = NSRect(x: (bounds.width - pw) / 2, y: (bounds.height - ph) / 2, width: pw, height: ph)
        label.frame = NSRect(x: 12, y: (ph - 20) / 2, width: pw - 24, height: 20)
    }
}

@MainActor
private final class DesktopLockNotice: NSStackView {
    var onDismiss: (() -> Void)?
    private let label = NSTextField(wrappingLabelWithString: "")
    private let close = NSButton(title: "✕", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.85).cgColor
        layer?.cornerRadius = 10
        edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        label.textColor = .white
        label.font = .systemFont(ofSize: 12)
        label.maximumNumberOfLines = 2
        label.preferredMaxLayoutWidth = 590
        close.isBordered = false
        close.contentTintColor = .white
        close.refusesFirstResponder = true
        close.target = self
        close.action = #selector(dismiss)
        close.setContentCompressionResistancePriority(.required, for: .horizontal)
        addArrangedSubview(label)
        addArrangedSubview(close)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) === close ? close : nil
    }

    func update(state: HostLockStateSnapshot, dismissible: Bool) {
        close.isHidden = !dismissible
        close.toolTip = L10n.t("btn.close")
        close.setAccessibilityLabel(close.toolTip)
        label.stringValue = dismissible
            ? L10n.t(HostLockOverlayBannerView.hintKey(phase: state.phase, hint: state.statusHint)) + " · " + L10n.t("lock.manual_hint")
            : L10n.t("lock.overlay_unlocking")
    }

    @objc private func dismiss() { onDismiss?() }
}

@MainActor
private final class HostLockOverlayBannerView: NSView {
    var onRetry: (() -> Void)?
    var onManualUnlock: (() -> Void)?

    private let blurView = NSVisualEffectView()
    private let tintView = NSView()
    private let cardView = NSView()
    private let stack = NSStackView()
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "", target: nil, action: nil)
    private let manualButton = NSButton(title: "", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        blurView.blendingMode = .behindWindow
        blurView.material = .hudWindow
        appearance = NSAppearance(named: .darkAqua)
        blurView.state = .active
        blurView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blurView)

        tintView.wantsLayer = true
        tintView.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.48).cgColor
        tintView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tintView)

        cardView.wantsLayer = true
        cardView.layer?.backgroundColor = NSColor(white: 0.14, alpha: 0.96).cgColor
        cardView.layer?.cornerRadius = 14
        cardView.layer?.borderWidth = 1
        cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        cardView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardView)

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false

        icon.symbolConfiguration = .init(pointSize: 21, weight: .medium)
        icon.setAccessibilityElement(false)

        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .white
        textLabel.font = .systemFont(ofSize: 13)
        textLabel.textColor = .white.withAlphaComponent(0.82)
        for label in [titleLabel, textLabel] {
            label.alignment = .center
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        for button in [manualButton, retryButton] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.refusesFirstResponder = true
            button.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        retryButton.target = self
        retryButton.action = #selector(retryClicked)
        manualButton.isBordered = false
        manualButton.wantsLayer = true
        manualButton.layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.38, blue: 0.86, alpha: 1).cgColor
        manualButton.layer?.cornerRadius = 16
        manualButton.contentTintColor = .white
        manualButton.font = .systemFont(ofSize: 13, weight: .semibold)
        manualButton.target = self
        manualButton.action = #selector(manualClicked)

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(titleLabel)
        stack.setCustomSpacing(4, after: titleLabel)
        stack.addArrangedSubview(textLabel)
        stack.addArrangedSubview(manualButton)
        stack.addArrangedSubview(retryButton)
        cardView.addSubview(stack)

        let preferredWidth = cardView.widthAnchor.constraint(equalToConstant: 324)
        preferredWidth.priority = .init(499)
        let availableWidth = cardView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24)
        availableWidth.priority = .init(500)
        NSLayoutConstraint.activate([
            preferredWidth,
            manualButton.heightAnchor.constraint(equalToConstant: 32),
            titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            textLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            manualButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            retryButton.widthAnchor.constraint(equalTo: stack.widthAnchor),

            blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
            blurView.topAnchor.constraint(equalTo: topAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tintView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintView.topAnchor.constraint(equalTo: topAnchor),
            tintView.bottomAnchor.constraint(equalTo: bottomAnchor),

            cardView.centerXAnchor.constraint(equalTo: centerXAnchor),
            cardView.centerYAnchor.constraint(equalTo: centerYAnchor),
            availableWidth,

            stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -20),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(state: HostLockStateSnapshot, retry: Bool) {
        manualButton.title = L10n.t("lock.btn_manual_unlock")
        retryButton.title = L10n.t("lock.btn_retry")
        retryButton.isHidden = !retry
        manualButton.toolTip = manualButton.title
        let unlocking = state.phase == 3
        spinner.isHidden = !unlocking
        if unlocking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        icon.isHidden = unlocking
        let failed = state.phase == 4
        icon.image = NSImage(systemSymbolName: failed ? "exclamationmark.triangle.fill" : "lock.fill", accessibilityDescription: nil)
        icon.contentTintColor = failed ? .systemOrange : .white

        let key = unlocking ? "lock.overlay_unlocking" : Self.hintKey(phase: state.phase, hint: state.statusHint)
        titleLabel.isHidden = key != "lock.hint_locked_generic"
        titleLabel.stringValue = L10n.t("lock.hint_locked_generic")
        textLabel.stringValue = L10n.t(titleLabel.isHidden ? key : "lock.overlay_detail")
    }

    @objc private func retryClicked() {
        onRetry?()
    }

    @objc private func manualClicked() { onManualUnlock?() }

    static func hintKey(phase: Int, hint: String) -> String {
        switch hint {
        case "disabled_on_host": return "lock.hint_disabled"
        case "no_secret": return "lock.hint_no_secret"
        case "needs_helper": return "lock.hint_needs_helper"
        case "needs_accessibility": return "lock.hint_needs_accessibility"
        case "peer_not_allowed": return "lock.hint_peer_not_allowed"
        case "untrusted_peer": return "lock.hint_untrusted"
        case "rate_limited": return "lock.hint_rate_limited"
        case "wrong_secret": return "lock.hint_wrong_secret"
        case "timeout": return "lock.hint_timeout"
        case "unsupported": return "lock.hint_unsupported"
        default:
            return phase == 4 ? "lock.hint_failed_generic" : "lock.hint_locked_generic"
        }
    }
}
