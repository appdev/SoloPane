import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

// MARK: - Borderless Non-Activating Black Screen Window

private final class PrivacyBlackScreenWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - PrivacyScreenManager (macOS Black-Screen Privacy Shield)

/// Renders full-screen pure-black overlay windows over all physical displays on macOS while
/// keeping remote desktop capture (ScreenCaptureKit) completely unobstructed.
///
/// Dual-layer capture exclusion:
/// 1. `NSWindow.sharingType = .none` hides the overlay from legacy WindowServer capture paths.
/// 2. `currentOverlayWindowIDs()` exposes every overlay's `CGWindowID` so `ScreenCaptureEngine`
///    explicitly excludes them via `SCContentFilter(display:excludingWindows:)`.
///
/// Local safety:
/// - Global Carbon hotkey `⌃⌥Esc` immediately dismisses the black screen from the physical keyboard.
/// - Disconnecting the remote client, stopping host sharing, or quitting OpenUU always dismisses it.
@MainActor
final class PrivacyScreenManager {
    static let shared = PrivacyScreenManager()

    /// Thread-safe snapshot of active overlay `CGWindowID`s for `ScreenCaptureEngine`.
    private nonisolated static let activeWindowIDsLock = OSAllocatedUnfairLock<Set<CGWindowID>>(initialState: [])

    nonisolated static func currentOverlayWindowIDs() -> Set<CGWindowID> {
        activeWindowIDsLock.withLock { $0 }
    }

    private(set) var isActive: Bool = false

    /// Called whenever the active state changes (e.g. remote toggle or local `⌃⌥Esc` exit).
    var onStateChanged: ((Bool, String) -> Void)?

    /// Called whenever overlay windows are created, rebuilt, or dismissed so active
    /// `SCStream` desktop captures can update their `SCContentFilter` immediately.
    var onOverlayWindowsChanged: ((Set<CGWindowID>) -> Void)?

    /// Optional display ID to skip (e.g. a headless virtual display that has no physical panel).
    var excludedDisplayIDProvider: (() -> CGDirectDisplayID?)?

    /// Returns whether pressing `⌃⌥Esc` while bright is allowed to re-enter black screen
    /// (true while a remote client is connected and privacy black screen is enabled).
    var canReenterOnLocalHotkey: (() -> Bool)?

    private var overlayWindows: [CGDirectDisplayID: NSWindow] = [:]
    private var currentWindowLevel: Int = Int(CGWindowLevelForKey(.screenSaverWindow))
    private let baseWindowLevel: Int = Int(CGWindowLevelForKey(.screenSaverWindow))
    private let maxProtectedWindowLevel: Int = max(
        Int(CGWindowLevelForKey(.screenSaverWindow)) + 200,
        Int(CGWindowLevelForKey(.maximumWindow)) - 2
    )

    private var screenParamsObserver: NSObjectProtocol?
    private var screenChangeWorkItem: DispatchWorkItem?
    private var levelGuardTimer: Timer?
    private var lastLevelCheckTime: CFTimeInterval = 0

    // Local toggle hotkey (`⌃⌥Esc`): stays armed throughout an active remote session.
    private var hotkeyArmedForSession: Bool = false
    private var lastHotkeyToggleTime: CFTimeInterval = 0
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyEventHandlerRef: EventHandlerRef?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                PrivacyScreenManager.shared.disable(reason: "app_terminate")
            }
        }
    }

    // MARK: - Public Control

    /// Arms or disarms the `⌃⌥Esc` toggle hotkey for the duration of an active remote session.
    func setSessionHotkeyArmed(_ armed: Bool) {
        hotkeyArmedForSession = armed
        if armed || isActive {
            registerEmergencyExitShortcut()
        } else {
            unregisterEmergencyExitShortcut()
        }
    }

    func setEnabled(_ enabled: Bool, reason: String = "remote") {
        if enabled {
            enable(reason: reason)
        } else {
            disable(reason: reason)
        }
    }

    func enable(reason: String = "remote") {
        guard !isActive else {
            // Re-assert z-order and ensure capture filter is up to date.
            reassertOverlayOrder()
            onOverlayWindowsChanged?(Self.currentOverlayWindowIDs())
            return
        }

        isActive = true
        currentWindowLevel = baseWindowLevel
        rebuildOverlayWindows()
        registerScreenParametersObserver()
        registerEmergencyExitShortcut()
        startWindowLevelProtection()

        OpenUULogger.shared.info(
            "PRIVACY",
            "black screen enabled reason=\(reason) windows=\(overlayWindows.count) level=\(currentWindowLevel)"
        )
        onStateChanged?(true, reason)
    }

    func disable(reason: String = "remote", keepHotkeyArmed: Bool = false) {
        let wasActive = isActive
        isActive = false
        if !keepHotkeyArmed {
            hotkeyArmedForSession = false
        }

        stopWindowLevelProtection()
        if !hotkeyArmedForSession {
            unregisterEmergencyExitShortcut()
        }
        unregisterScreenParametersObserver()
        teardownOverlayWindows()

        if wasActive {
            OpenUULogger.shared.info("PRIVACY", "black screen disabled reason=\(reason)")
            onStateChanged?(false, reason)
        }
    }

    /// Invoked by the Carbon hotkey handler when the physical user presses `⌃⌥Esc`.
    /// Toggles black screen off when active, or re-enters black screen if still in an active remote session.
    fileprivate func handleLocalToggleHotkey() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastHotkeyToggleTime >= 0.25 else { return }
        lastHotkeyToggleTime = now

        if isActive {
            OpenUULogger.shared.info("PRIVACY", "local hotkey (⌃⌥Esc) toggled black screen OFF")
            disable(reason: "local_exit", keepHotkeyArmed: hotkeyArmedForSession)
        } else if canReenterOnLocalHotkey?() == true {
            OpenUULogger.shared.info("PRIVACY", "local hotkey (⌃⌥Esc) toggled black screen ON")
            enable(reason: "local_reenter")
        }
    }

    // MARK: - Overlay Window Management

    private func rebuildOverlayWindows() {
        let skipDisplayID = excludedDisplayIDProvider?()
        let targetScreens = NSScreen.screens.filter { screen in
            guard let did = Self.displayID(for: screen) else { return true }
            if let skipDisplayID, skipDisplayID != 0, did == skipDisplayID {
                return false
            }
            return true
        }

        // Fall back to all screens if every screen was filtered out unexpectedly.
        let screensToCover = targetScreens.isEmpty ? NSScreen.screens : targetScreens
        var activeDisplayIDs = Set<CGDirectDisplayID>()
        var didChangeWindowSet = false

        for screen in screensToCover {
            let did = Self.displayID(for: screen) ?? CGMainDisplayID()
            activeDisplayIDs.insert(did)

            if let existing = overlayWindows[did] {
                if existing.frame != screen.frame {
                    existing.setFrame(screen.frame, display: true)
                }
                existing.level = NSWindow.Level(rawValue: currentWindowLevel)
                existing.orderFrontRegardless()
            } else {
                let win = makeOverlayWindow(for: screen, level: currentWindowLevel)
                overlayWindows[did] = win
                didChangeWindowSet = true
            }
        }

        // Remove stale windows for disconnected displays.
        for (did, win) in overlayWindows where !activeDisplayIDs.contains(did) {
            win.orderOut(nil)
            win.close()
            overlayWindows.removeValue(forKey: did)
            didChangeWindowSet = true
        }

        let ids = publishActiveWindowIDs()
        if didChangeWindowSet || !ids.isEmpty {
            onOverlayWindowsChanged?(ids)
        }
    }

    private func makeOverlayWindow(for screen: NSScreen, level: Int) -> NSWindow {
        let window = PrivacyBlackScreenWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.setFrame(screen.frame, display: false)
        // CRITICAL: Keep `isOpaque = false` with alpha 0.996 instead of `isOpaque = true` (1.0).
        // Visually indistinguishable from pure black on 8-bit/10-bit displays, while preventing
        // macOS WindowServer from marking every underlying window as 100% occluded (which stalls
        // AppKit repaints and ScreenCaptureKit damage frames, freezing the remote video stream).
        let privacyBlack = NSColor(calibratedWhite: 0.0, alpha: 0.996)
        window.backgroundColor = privacyBlack
        window.isOpaque = false
        window.hasShadow = false
        window.sharingType = .none
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        window.level = NSWindow.Level(rawValue: level)

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layer?.backgroundColor = privacyBlack.cgColor
        view.autoresizingMask = [.width, .height]
        window.contentView = view

        window.orderFrontRegardless()
        return window
    }

    private func teardownOverlayWindows() {
        let hadWindows = !overlayWindows.isEmpty
        for (_, win) in overlayWindows {
            win.orderOut(nil)
            win.close()
        }
        overlayWindows.removeAll()
        let ids = publishActiveWindowIDs()
        if hadWindows {
            onOverlayWindowsChanged?(ids)
        }
    }

    private func reassertOverlayOrder() {
        for (_, win) in overlayWindows {
            win.level = NSWindow.Level(rawValue: currentWindowLevel)
            win.orderFrontRegardless()
        }
    }

    @discardableResult
    private func publishActiveWindowIDs() -> Set<CGWindowID> {
        let ids = Set(
            overlayWindows.values.compactMap { win -> CGWindowID? in
                let num = win.windowNumber
                return num > 0 ? CGWindowID(num) : nil
            }
        )
        Self.activeWindowIDsLock.withLock { $0 = ids }
        return ids
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }

    // MARK: - Screen Parameter Coalescing

    private func registerScreenParametersObserver() {
        unregisterScreenParametersObserver()
        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleScreenParametersUpdate()
            }
        }
    }

    private func unregisterScreenParametersObserver() {
        screenChangeWorkItem?.cancel()
        screenChangeWorkItem = nil
        if let obs = screenParamsObserver {
            NotificationCenter.default.removeObserver(obs)
            screenParamsObserver = nil
        }
    }

    private func scheduleScreenParametersUpdate() {
        guard isActive else { return }
        screenChangeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.rebuildOverlayWindows()
                OpenUULogger.shared.info("PRIVACY", "rebuilt black screen overlays after screen parameter change")
            }
        }
        screenChangeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    // MARK: - Window Level Protection (Keep Black Screen Above Popups/Panels)

    private func startWindowLevelProtection() {
        stopWindowLevelProtection()
        levelGuardTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkAndProtectWindowLevel()
            }
        }
    }

    private func stopWindowLevelProtection() {
        levelGuardTimer?.invalidate()
        levelGuardTimer = nil
    }

    private func checkAndProtectWindowLevel() {
        guard isActive, !overlayWindows.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastLevelCheckTime >= 0.4 else { return }
        lastLevelCheckTime = now

        let ownPID = pid_t(ProcessInfo.processInfo.processIdentifier)
        let ownWindowIDs = Self.currentOverlayWindowIDs()
        guard !ownWindowIDs.isEmpty else { return }

        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return
        }

        // `CGWindowListCopyWindowInfo` returns windows ordered front-to-back.
        // Any foreign on-screen window appearing BEFORE our overlays with layer >= currentWindowLevel
        // could obscure the black screen.
        var highestIntrudingLayer: Int?
        var intrudingOwner: String = ""

        for info in rawList {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            if ownWindowIDs.contains(wid) {
                break
            }
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            if pid == ownPID { continue }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }

            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer >= currentWindowLevel && layer < maxProtectedWindowLevel {
                if highestIntrudingLayer == nil || layer > highestIntrudingLayer! {
                    highestIntrudingLayer = layer
                    intrudingOwner = (info[kCGWindowOwnerName as String] as? String) ?? "unknown"
                }
            }
        }

        if let intruding = highestIntrudingLayer {
            let nextLevel = min(intruding + 1, maxProtectedWindowLevel)
            if nextLevel > currentWindowLevel {
                currentWindowLevel = nextLevel
                OpenUULogger.shared.info(
                    "PRIVACY",
                    "elevated black screen window level to \(currentWindowLevel) above owner=\(intrudingOwner)"
                )
            }
            reassertOverlayOrder()
        }
    }

    // MARK: - Local Toggle Hotkey (⌃⌥Esc)

    private func registerEmergencyExitShortcut() {
        // Already registered — keep existing Carbon hotkey / monitors alive.
        if hotKeyRef != nil || globalKeyMonitor != nil { return }

        // 1. Carbon global hotkey (`⌃⌥Esc`): works system-wide without requiring Accessibility.
        var carbonRegistered = false
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            privacyScreenHotKeyHandler,
            1,
            &eventSpec,
            nil,
            &hotKeyEventHandlerRef
        )
        if installStatus == noErr {
            let hotKeyID = EventHotKeyID(signature: 0x4F55_5053, id: 1) // 'OUPS'
            let modifiers = UInt32(controlKey | optionKey)
            let regStatus = RegisterEventHotKey(
                UInt32(kVK_Escape),
                modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if regStatus == noErr {
                carbonRegistered = true
            } else {
                OpenUULogger.shared.warn("PRIVACY", "RegisterEventHotKey failed status=\(regStatus)")
            }
        } else {
            OpenUULogger.shared.warn("PRIVACY", "InstallEventHandler failed status=\(installStatus)")
        }

        // 2. Fallback to NSEvent monitors only if Carbon registration failed (prevents double-toggle).
        if !carbonRegistered {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
                if Self.isEmergencyExitKeyEvent(event) {
                    Task { @MainActor in
                        PrivacyScreenManager.shared.handleLocalToggleHotkey()
                    }
                }
            }
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                if Self.isEmergencyExitKeyEvent(event) {
                    Task { @MainActor in
                        PrivacyScreenManager.shared.handleLocalToggleHotkey()
                    }
                    return nil
                }
                return event
            }
        }
    }

    private func unregisterEmergencyExitShortcut() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = hotKeyEventHandlerRef {
            RemoveEventHandler(handler)
            hotKeyEventHandlerRef = nil
        }
        if let mon = globalKeyMonitor {
            NSEvent.removeMonitor(mon)
            globalKeyMonitor = nil
        }
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
            localKeyMonitor = nil
        }
    }

    private nonisolated static func isEmergencyExitKeyEvent(_ event: NSEvent) -> Bool {
        guard event.keyCode == UInt16(kVK_Escape) else { return false }
        let mods = event.modifierFlags.intersection([.control, .option, .command, .shift])
        return mods == [.control, .option]
    }
}

// MARK: - Carbon Hotkey Trampoline

private func privacyScreenHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    Task { @MainActor in
        PrivacyScreenManager.shared.handleLocalToggleHotkey()
    }
    return noErr
}
