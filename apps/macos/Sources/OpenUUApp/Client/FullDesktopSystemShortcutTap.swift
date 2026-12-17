import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Intercepts macOS system-level and third-party global shortcuts (e.g. `⌘Space` Spotlight/Raycast/Tinycast,
/// `⌘Tab` App Switcher, `⌘Q`, `⌘H`, `⌘M`, `⌘\``, `⇧⌘3/4/5`, `⌃↑`/`⌃↓`) ONLY while a **Full Desktop**
/// remote proxy window is active and focused, forwarding them to the remote host instead of triggering
/// local macOS actions.
///
/// Explicitly preserves local IME switching (`⌃Space`, `CapsLock`, `Globe`) and macOS Space switching
/// (`⌃←`, `⌃→`) so users can always type with local IME and switch back to local Spaces.
@MainActor
final class FullDesktopSystemShortcutTap {
    private weak var window: NSWindow?
    private let bridge: any ProxyInputSink
    private let windowIDProvider: () -> UInt32

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var interceptedKeys: [UInt16: (windowID: UInt32, modifiers: UInt32)] = [:]
    private var activeCmdTabSession = false

    var isRunning: Bool { eventTap != nil }

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static func promptAccessibilityPermission() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let opts = [key: kCFBooleanTrue] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    init(
        window: NSWindow,
        bridge: any ProxyInputSink,
        windowIDProvider: @escaping () -> UInt32
    ) {
        self.window = window
        self.bridge = bridge
        self.windowIDProvider = windowIDProvider
    }

    @discardableResult
    func start() -> Bool {
        if eventTap != nil {
            return true
        }
        guard AXIsProcessTrusted() else {
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let flagsRaw = event.flags.rawValue
                let rawKeyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                let manager = Unmanaged<FullDesktopSystemShortcutTap>.fromOpaque(userInfo).takeUnretainedValue()
                let shouldSwallow = MainActor.assumeIsolated {
                    manager.handleTapEvent(
                        type: type,
                        flags: CGEventFlags(rawValue: flagsRaw),
                        rawKeyCode: rawKeyCode,
                        isRepeat: isRepeat
                    )
                }
                return shouldSwallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        OpenUULogger.shared.info("INPUT", "FullDesktopSystemShortcutTap started")
        return true
    }

    func stop() {
        releaseTransientState()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if eventTap != nil {
            OpenUULogger.shared.info("INPUT", "FullDesktopSystemShortcutTap stopped")
        }
        eventTap = nil
        runLoopSource = nil
    }

    func handleWindowResignedKey() {
        releaseTransientState()
    }

    private func releaseTransientState() {
        for (rawKeyCode, entry) in interceptedKeys {
            bridge.sendKey(
                windowID: entry.windowID,
                keyCode: UInt32(rawKeyCode),
                isDown: false,
                isRepeat: false,
                modifiers: entry.modifiers
            )
        }
        interceptedKeys.removeAll()
        let winID = windowIDProvider()
        if activeCmdTabSession && winID == MultiWindowCaptureManager.fullDesktopWindowID {
            // Release Command modifier on remote Host so macOS App Switcher dismisses cleanly.
            bridge.sendKey(windowID: winID, keyCode: 55 /* Left Command */, isDown: false, isRepeat: false, modifiers: 0)
        }
        activeCmdTabSession = false
    }

    /// Returns `true` if the event was forwarded to the remote host and should be swallowed locally.
    private func handleTapEvent(
        type: CGEventType,
        flags: CGEventFlags,
        rawKeyCode: UInt16,
        isRepeat: Bool
    ) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        guard NSApp.isActive,
              let win = window,
              win.isKeyWindow,
              win.isVisible else {
            return false
        }

        let remoteWinID = windowIDProvider()
        guard remoteWinID == MultiWindowCaptureManager.fullDesktopWindowID else {
            return false
        }

        // Let local Ctrl+Option+Left/Right pass through to ProxyInteractiveView for multi-display switching.
        if (type == .keyDown || type == .keyUp) && (rawKeyCode == 123 || rawKeyCode == 124) {
            let hasCtrlOpt = flags.contains(.maskControl) && flags.contains(.maskAlternate)
            let hasCmdOrShift = flags.contains(.maskCommand) || flags.contains(.maskShift)
            if hasCtrlOpt && !hasCmdOrShift {
                return false
            }
        }

        let modMask = Self.modifierMask(from: flags)

        if type == .flagsChanged {
            // Never swallow local flagsChanged so local macOS modifier state stays accurate.
            // If a remote Cmd+Tab session was active and Command was just released, forward the
            // Command key-up so the remote macOS App Switcher confirms and switches apps.
            if activeCmdTabSession && !flags.contains(.maskCommand) {
                activeCmdTabSession = false
                bridge.sendKey(
                    windowID: remoteWinID,
                    keyCode: 55 /* Left Command */,
                    isDown: false,
                    isRepeat: false,
                    modifiers: modMask
                )
            }
            return false
        }

        if type == .keyUp {
            guard let entry = interceptedKeys.removeValue(forKey: rawKeyCode) else {
                return false
            }
            bridge.sendKey(
                windowID: entry.windowID,
                keyCode: UInt32(rawKeyCode),
                isDown: false,
                isRepeat: false,
                modifiers: entry.modifiers
            )
            return true
        }

        guard type == .keyDown else {
            return false
        }

        guard Self.shouldInterceptSystemShortcut(keyCode: rawKeyCode, flags: flags) else {
            return false
        }

        interceptedKeys[rawKeyCode] = (windowID: remoteWinID, modifiers: modMask)
        if rawKeyCode == 48 /* Tab */ && flags.contains(.maskCommand) {
            activeCmdTabSession = true
        }

        bridge.sendKey(
            windowID: remoteWinID,
            keyCode: UInt32(rawKeyCode),
            isDown: true,
            isRepeat: isRepeat,
            modifiers: modMask
        )
        return true
    }

    /// Returns `true` only for macOS system/global shortcuts that WindowServer or third-party launchers
    /// would otherwise steal before `NSView.keyDown`. Explicitly excludes `⌃Space` (local IME switch)
    /// and `⌃←`/`⌃→` (local macOS Space switch).
    private static func shouldInterceptSystemShortcut(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        let hasCmd = flags.contains(.maskCommand)
        let hasCtrl = flags.contains(.maskControl)
        let hasShift = flags.contains(.maskShift)

        if hasCmd {
            switch keyCode {
            case 49: // ⌘Space / ⌥⌘Space / ⇧⌘Space (Spotlight, Raycast, Tinycast, Alfred, Finder search)
                return true
            case 48: // ⌘Tab / ⇧⌘Tab (App Switcher)
                return true
            case 12: // ⌘Q (Quit remote app instead of local OpenUU)
                return true
            case 4:  // ⌘H / ⌥⌘H (Hide remote app instead of local OpenUU)
                return true
            case 46: // ⌘M (Minimize remote window instead of local OpenUU)
                return true
            case 50: // ⌘` / ⇧⌘` (Cycle remote app windows instead of local OpenUU windows)
                return true
            case 20, 21, 23: // ⇧⌘3, ⇧⌘4, ⇧⌘5 (Remote screenshot)
                return hasShift
            default:
                return false
            }
        }

        if hasCtrl && !hasCmd {
            switch keyCode {
            case 126, 125: // ⌃↑ (Mission Control), ⌃↓ (App Exposé)
                return true
            default:
                return false
            }
        }

        return false
    }

    private static func modifierMask(from flags: CGEventFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.maskShift) { mask |= 1 }
        if flags.contains(.maskControl) { mask |= 2 }
        if flags.contains(.maskAlternate) { mask |= 4 }
        if flags.contains(.maskCommand) { mask |= 8 }
        return mask
    }
}
