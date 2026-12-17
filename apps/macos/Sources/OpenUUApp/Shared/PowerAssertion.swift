import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt

/// Coordinates macOS Host power assertions and on-demand display wake:
/// 1. While Host is listening (`hostListening == true`), holds `PreventUserIdleSystemSleep` (like `caffeinate -i`)
///    so the Mac remains reachable over LAN/WAN while allowing its physical screen to turn off normally when idle.
/// 2. Only while an authenticated remote client is actively connected (`activeClientConnected == true`) AND
///    `preventDisplaySleepDuringSession == true`, holds `PreventUserIdleDisplaySleep` (like `caffeinate -d`).
/// 3. When a remote client connects, requests desktop/window capture, or injects input while the display is asleep,
///    wakes the physical display via `IOPMAssertionDeclareUserActivity(..., kIOPMUserActiveLocal, ...)` so
///    `ScreenCaptureKit` can render frames and operations remain visible on the physical screen (per #36 security policy).
final class SleepPreventer: @unchecked Sendable {
    private static let preventIdleSystemSleepType = "PreventUserIdleSystemSleep"
    private static let preventIdleDisplaySleepType = "PreventUserIdleDisplaySleep"

    private let lock = NSLock()
    private var systemSleepAssertionID: IOPMAssertionID = 0
    private var hasSystemSleepAssertion = false

    private var displaySleepAssertionID: IOPMAssertionID = 0
    private var hasDisplaySleepAssertion = false

    private var userActivityAssertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private var lastUserActivityDeclaredAt: CFAbsoluteTime = 0
    private var lastWakeTimeoutAt: CFAbsoluteTime = 0

    /// Returns `true` when the main online display is currently in Display Sleep.
    static func isMainDisplayAsleep() -> Bool {
        let mainID = CGMainDisplayID()
        guard mainID != 0 else { return false }
        if CGDisplayIsOnline(mainID) == 0 {
            return false
        }
        return CGDisplayIsAsleep(mainID) != 0
    }

    private func hasRecentWakeTimeout() -> Bool {
        lock.withLock {
            (CFAbsoluteTimeGetCurrent() - lastWakeTimeoutAt) < 15.0
        }
    }

    private func recordWakeOutcome(didWake: Bool) {
        lock.withLock {
            lastWakeTimeoutAt = didWake ? 0 : CFAbsoluteTimeGetCurrent()
        }
    }

    /// Returns `true` if `isMainDisplayAsleep()` is true and we haven't recently confirmed an unwakeable headless panel.
    func isDisplayEffectivelyAsleep() -> Bool {
        guard Self.isMainDisplayAsleep() else { return false }
        return !hasRecentWakeTimeout()
    }

    func updateState(
        hostListening: Bool,
        activeClientConnected: Bool,
        preventDisplaySleepDuringSession: Bool
    ) {
        let wantSystemAwake = hostListening
        let wantDisplayAwake = hostListening && activeClientConnected && preventDisplaySleepDuringSession
        let reason = L10n.t("power.assertion_reason") as CFString

        lock.lock()
        defer { lock.unlock() }

        if wantSystemAwake != hasSystemSleepAssertion {
            if wantSystemAwake {
                var id: IOPMAssertionID = 0
                let status = IOPMAssertionCreateWithName(
                    Self.preventIdleSystemSleepType as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason,
                    &id
                )
                if status == kIOReturnSuccess {
                    systemSleepAssertionID = id
                    hasSystemSleepAssertion = true
                    OpenUULogger.shared.info("POWER", "acquired PreventUserIdleSystemSleep while Host is listening")
                }
            } else if hasSystemSleepAssertion {
                IOPMAssertionRelease(systemSleepAssertionID)
                systemSleepAssertionID = 0
                hasSystemSleepAssertion = false
                OpenUULogger.shared.info("POWER", "released PreventUserIdleSystemSleep")
            }
        }

        if wantDisplayAwake != hasDisplaySleepAssertion {
            if wantDisplayAwake {
                var id: IOPMAssertionID = 0
                let status = IOPMAssertionCreateWithName(
                    Self.preventIdleDisplaySleepType as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason,
                    &id
                )
                if status == kIOReturnSuccess {
                    displaySleepAssertionID = id
                    hasDisplaySleepAssertion = true
                    OpenUULogger.shared.info("POWER", "acquired PreventUserIdleDisplaySleep for active remote session")
                }
            } else if hasDisplaySleepAssertion {
                IOPMAssertionRelease(displaySleepAssertionID)
                displaySleepAssertionID = 0
                hasDisplaySleepAssertion = false
                OpenUULogger.shared.info("POWER", "released PreventUserIdleDisplaySleep (display may now sleep when idle)")
            }
        }
    }

    func releaseAll() {
        updateState(
            hostListening: false,
            activeClientConnected: false,
            preventDisplaySleepDuringSession: false
        )
    }

    /// Declares local user activity to power on a sleeping display (or reset display dim timer when `force == true`).
    /// Fast no-op when `force == false` and the main display is already awake.
    @discardableResult
    func wakeDisplay(force: Bool = false) -> Bool {
        let wasAsleep = Self.isMainDisplayAsleep()
        if !force && !wasAsleep {
            return false
        }

        let now = CFAbsoluteTimeGetCurrent()
        let reason = L10n.t("power.assertion_reason") as CFString

        lock.lock()
        if !force && (now - lastUserActivityDeclaredAt) < 0.8 {
            lock.unlock()
            return false
        }
        lastUserActivityDeclaredAt = now
        var actID = userActivityAssertionID
        let status = IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &actID)
        if status == kIOReturnSuccess {
            userActivityAssertionID = actID
        }
        lock.unlock()

        if wasAsleep {
            OpenUULogger.shared.info("POWER", "declared user activity to wake sleeping display (status=\(status))")
        }
        return status == kIOReturnSuccess
    }

    /// Wakes the display if it is asleep and waits until `CGDisplayIsAsleep(CGMainDisplayID()) == 0`
    /// (plus a brief compositor settle delay) so `ScreenCaptureKit` can capture live frames immediately.
    @discardableResult
    func ensureDisplayAwake(timeoutMs: Int = 2500) async -> Bool {
        if !Self.isMainDisplayAsleep() {
            return true
        }

        let skipBlockingWait = hasRecentWakeTimeout()

        wakeDisplay(force: true)
        if skipBlockingWait {
            return !Self.isMainDisplayAsleep()
        }

        let stepMs = 50
        let maxSteps = max(1, timeoutMs / stepMs)
        let midwayStep = max(1, maxSteps / 2)

        for step in 0..<maxSteps {
            try? await Task.sleep(for: .milliseconds(stepMs))
            if !Self.isMainDisplayAsleep() {
                recordWakeOutcome(didWake: true)
                // Give WindowServer / replayd a brief moment to finish restoring the display framebuffer.
                try? await Task.sleep(for: .milliseconds(160))
                OpenUULogger.shared.info("POWER", "display woke up after \((step + 1) * stepMs)ms")
                return true
            }
            if step == midwayStep {
                wakeDisplay(force: true)
            }
        }

        recordWakeOutcome(didWake: false)
        OpenUULogger.shared.warn("POWER", "display still reports asleep after \(timeoutMs)ms; proceeding with capture attempt")
        return false
    }

    /// Immediately locks the macOS screen using `SACLockScreenImmediate` from the system
    /// `login.framework` (same mechanism as Ctrl+Cmd+Q, no Accessibility permission required),
    /// falling back to `CGSession -suspend` or `pmset displaysleepnow` if unavailable.
    @discardableResult
    static func lockScreen() -> Bool {
        typealias SACLockScreenImmediateFn = @convention(c) () -> Void
        let frameworkPaths = [
            "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
            "/System/Library/PrivateFrameworks/login.framework/login",
        ]
        for path in frameworkPaths {
            if let handle = dlopen(path, RTLD_LAZY) {
                defer { dlclose(handle) }
                if let sym = dlsym(handle, "SACLockScreenImmediate") {
                    let fn = unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
                    fn()
                    OpenUULogger.shared.info("POWER", "locked host screen via SACLockScreenImmediate")
                    return true
                }
            }
        }

        let cgSessionPath = "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession"
        if FileManager.default.isExecutableFile(atPath: cgSessionPath) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: cgSessionPath)
            proc.arguments = ["-suspend"]
            if (try? proc.run()) != nil {
                OpenUULogger.shared.info("POWER", "locked host screen via CGSession -suspend")
                return true
            }
        }

        let pmset = Process()
        pmset.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        pmset.arguments = ["displaysleepnow"]
        if (try? pmset.run()) != nil {
            OpenUULogger.shared.warn("POWER", "SACLockScreenImmediate unavailable; fell back to pmset displaysleepnow")
            return true
        }

        OpenUULogger.shared.error("POWER", "failed to lock host screen: all methods unavailable")
        return false
    }

    deinit {
        if hasDisplaySleepAssertion {
            IOPMAssertionRelease(displaySleepAssertionID)
        }
        if hasSystemSleepAssertion {
            IOPMAssertionRelease(systemSleepAssertionID)
        }
    }
}
