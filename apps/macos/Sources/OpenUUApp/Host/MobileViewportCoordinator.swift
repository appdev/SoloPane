import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Persisted per-app font zoom memory (`⌘+` / `⌘-`) for supported macOS terminals and code editors.
struct MobileZoomBook: Codable, Sendable {
    static let supportedBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.zed.Zed"
    ]
    static let stepRange = -4...8

    var phoneSteps: [String: Int] = [:]
    var tabletSteps: [String: Int] = [:]
    var defaultPhoneSteps: Int = 2
    var defaultTabletSteps: Int = 0

    static func isZoomable(_ bundleID: String) -> Bool {
        supportedBundleIDs.contains(bundleID)
    }

    func targetSteps(for bundleID: String, deviceKind: String) -> Int {
        guard Self.isZoomable(bundleID) else { return 0 }
        let raw: Int
        if deviceKind == "tablet" {
            raw = tabletSteps[bundleID] ?? defaultTabletSteps
        } else {
            raw = phoneSteps[bundleID] ?? defaultPhoneSteps
        }
        return min(max(raw, Self.stepRange.lowerBound), Self.stepRange.upperBound)
    }

    mutating func recordSteps(_ steps: Int, for bundleID: String, deviceKind: String) {
        guard Self.isZoomable(bundleID) else { return }
        let clamped = min(max(steps, Self.stepRange.lowerBound), Self.stepRange.upperBound)
        if deviceKind == "tablet" {
            tabletSteps[bundleID] = clamped
        } else {
            phoneSteps[bundleID] = clamped
        }
    }
}

struct PlacedMobileWindowRecord: Codable, Sendable {
    var windowID: UInt32
    var pid: Int32
    var bundleID: String
    var title: String
    var originalX: Double
    var originalY: Double
    var originalWidth: Double
    var originalHeight: Double
    var wasFullScreen: Bool
    var wasMinimized: Bool
    var appliedZoomSteps: Int
    var placedWidth: Double
    var placedHeight: Double
    var hasPlacedGeometry: Bool?
    var userOverridden: Bool?
    var updatedAtEpochSec: Int64

    var originalFrame: CGRect {
        CGRect(x: originalX, y: originalY, width: originalWidth, height: originalHeight)
    }
}

/// Crash-safe coordinator for Snug-style in-place physical-screen window fitting,
/// terminal/editor font auto-zoom, and 100% non-destructive restoration (never moves open windows to a virtual display).
@MainActor
final class MobileViewportCoordinator {
    struct ActiveSpec: Equatable {
        var enabled: Bool
        var canvasWidthPt: CGFloat
        var canvasHeightPt: CGFloat
        var devicePixelRatio: CGFloat
        var preferredBaseWidth: Int
        var deviceKind: String
        var targetWindowID: UInt32
        var heightOverflowPolicy: UInt32 // 0 = proportional fit, 1 = preserve width
        var deferRestoreUntilDisconnect: Bool
        var disconnectGraceSecs: UInt32
    }

    private let virtualDisplayManager: VirtualDisplayManager
    private let ledgerURL: URL
    private let zoomBookURL: URL
    private(set) var zoomBook: MobileZoomBook
    private var placedRecords: [UInt32: PlacedMobileWindowRecord] = [:]
    private var leftBehindByBundle: [String: PlacedMobileWindowRecord] = [:]
    private var pendingSwitchRestoreTasks: [UInt32: Task<Void, Never>] = [:]
    private(set) var activeSpec: ActiveSpec?
    private var disconnectGraceTask: Task<Void, Never>?
    var onWindowFitted: ((UInt32) -> Void)?

    var activePlacedWindowID: UInt32 {
        activeSpec?.enabled == true ? (activeSpec?.targetWindowID ?? 0) : 0
    }

    var configuredDisconnectGraceSeconds: TimeInterval {
        TimeInterval(min(activeSpec?.disconnectGraceSecs ?? 15, 120))
    }

    init(virtualDisplayManager: VirtualDisplayManager) {
        self.virtualDisplayManager = virtualDisplayManager
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("OpenUU", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.ledgerURL = dir.appendingPathComponent("placed-mobile-windows.json")
        self.zoomBookURL = dir.appendingPathComponent("mobile-zoom.json")

        if let data = try? Data(contentsOf: zoomBookURL),
           let decoded = try? JSONDecoder().decode(MobileZoomBook.self, from: data) {
            self.zoomBook = decoded
        } else {
            self.zoomBook = MobileZoomBook()
        }

        restoreCrashLeftoversIfNeeded()
    }

    private func saveZoomBook() {
        if let data = try? JSONEncoder().encode(zoomBook) {
            try? data.write(to: zoomBookURL, options: .atomic)
        }
    }

    @discardableResult
    private func saveLedger() -> Bool {
        let list = Array(placedRecords.values)
        if list.isEmpty {
            try? FileManager.default.removeItem(at: ledgerURL)
            return true
        }
        guard let data = try? JSONEncoder().encode(list) else { return false }
        do {
            try data.write(to: ledgerURL, options: .atomic)
            return true
        } catch {
            OpenUULogger.shared.warn("MOBILE_VP", "failed to persist placed-mobile-windows.json: \(error.localizedDescription)")
            return false
        }
    }

    /// Restores any windows resized or zoomed from a prior unexpected exit.
    func restoreCrashLeftoversIfNeeded() {
        guard let data = try? Data(contentsOf: ledgerURL),
              let saved = try? JSONDecoder().decode([PlacedMobileWindowRecord].self, from: data),
              !saved.isEmpty else {
            return
        }
        OpenUULogger.shared.info("MOBILE_VP", "restoring \(saved.count) crash-leftover mobile window(s)")
        for rec in saved {
            _ = restoreSingleRecord(rec)
        }
        placedRecords.removeAll()
        try? FileManager.default.removeItem(at: ledgerURL)
    }

    func cancelDisconnectGrace() {
        disconnectGraceTask?.cancel()
        disconnectGraceTask = nil
    }

    private func cancelAllSwitchRestores() {
        for task in pendingSwitchRestoreTasks.values {
            task.cancel()
        }
        pendingSwitchRestoreTasks.removeAll()
    }

    private func cancelSwitchRestore(for windowID: UInt32) {
        pendingSwitchRestoreTasks.removeValue(forKey: windowID)?.cancel()
    }

    private func scheduleDebouncedSwitchRestore(for windowID: UInt32, delaySeconds: TimeInterval = 1.5) {
        guard placedRecords[windowID] != nil else { return }
        if pendingSwitchRestoreTasks[windowID] != nil { return }
        pendingSwitchRestoreTasks[windowID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            self.pendingSwitchRestoreTasks.removeValue(forKey: windowID)
            if self.activeSpec?.enabled == true && self.activeSpec?.targetWindowID == windowID {
                return
            }
            if let rec = self.placedRecords.removeValue(forKey: windowID) {
                if !self.restoreSingleRecord(rec) {
                    self.leftBehindByBundle[rec.bundleID] = rec
                }
                self.saveLedger()
            }
        }
    }

    /// Holds fitted window state for `seconds` across brief mobile network switches (Wi-Fi <-> 5G),
    /// then restores original desktop window frames & font zoom if the client has not reconnected.
    func scheduleDisconnectGraceRestore(
        seconds: TimeInterval? = nil,
        keepDesktopVirtualDisplay: Bool = false,
        onRestored: (@MainActor () -> Void)? = nil
    ) {
        guard activeSpec?.enabled == true || !placedRecords.isEmpty else {
            onRestored?()
            return
        }
        let effectiveSeconds = max(0.0, seconds ?? configuredDisconnectGraceSeconds)
        disconnectGraceTask?.cancel()
        if effectiveSeconds <= 0.05 {
            disconnectGraceTask = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.restoreAll(destroyMobileVirtualDisplay: !keepDesktopVirtualDisplay)
                onRestored?()
            }
            return
        }
        disconnectGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(effectiveSeconds))
            guard !Task.isCancelled, let self else { return }
            self.disconnectGraceTask = nil
            await self.restoreAll(destroyMobileVirtualDisplay: !keepDesktopVirtualDisplay)
            onRestored?()
        }
    }

    func currentZoomSteps(for bundleID: String, deviceKind: String = "phone") -> Int {
        zoomBook.targetSteps(for: bundleID, deviceKind: deviceKind)
    }

    /// Restores a specific placed window before closing it so the app does not persist mobile dimensions or font zoom.
    func restoreBeforeClosing(windowID: UInt32) {
        cancelSwitchRestore(for: windowID)
        guard let rec = placedRecords.removeValue(forKey: windowID) else { return }
        _ = restoreSingleRecord(rec)
        saveLedger()
    }

    func restoreAll(destroyMobileVirtualDisplay: Bool = false) async {
        cancelDisconnectGrace()
        cancelAllSwitchRestores()
        activeSpec = nil
        let records = Array(placedRecords.values)
        placedRecords.removeAll()
        saveLedger()

        for rec in records {
            _ = restoreSingleRecord(rec)
        }
        if destroyMobileVirtualDisplay && virtualDisplayManager.isMobileViewportActive {
            virtualDisplayManager.destroyVirtualDisplay()
        }
    }

    // swiftlint:disable:next function_parameter_count
    func handleViewportRequest(
        enabled: Bool,
        canvasWidthPt: Float,
        canvasHeightPt: Float,
        devicePixelRatio: Float,
        preferredBaseWidth: UInt32,
        deviceKind: String,
        targetWindowID: UInt32,
        fontZoomDelta: Int32,
        hasDefaultZoomOverride: Bool,
        defaultZoomSteps: Int32,
        heightOverflowPolicy: UInt32 = 0,
        deferRestoreUntilDisconnect: Bool = false,
        hasDisconnectGraceOverride: Bool = false,
        disconnectGraceSecs: UInt32 = 15,
        forceRestoreAll: Bool = false,
        keepDesktopVirtualDisplay: Bool = false
    ) async {
        cancelDisconnectGrace()
        let normalizedKind = (deviceKind == "tablet") ? "tablet" : "phone"

        if hasDefaultZoomOverride {
            let clamped = min(max(Int(defaultZoomSteps), MobileZoomBook.stepRange.lowerBound), MobileZoomBook.stepRange.upperBound)
            if normalizedKind == "tablet" {
                if zoomBook.defaultTabletSteps != clamped {
                    zoomBook.defaultTabletSteps = clamped
                    zoomBook.tabletSteps.removeAll()
                    saveZoomBook()
                }
            } else {
                if zoomBook.defaultPhoneSteps != clamped {
                    zoomBook.defaultPhoneSteps = clamped
                    zoomBook.phoneSteps.removeAll()
                    saveZoomBook()
                }
            }
        }

        if forceRestoreAll || !enabled {
            await restoreAll(destroyMobileVirtualDisplay: !keepDesktopVirtualDisplay)
            return
        }

        let effectiveGrace: UInt32 = hasDisconnectGraceOverride ? min(disconnectGraceSecs, 120) : 15
        let spec = ActiveSpec(
            enabled: true,
            canvasWidthPt: CGFloat(max(canvasWidthPt, 200)),
            canvasHeightPt: CGFloat(max(canvasHeightPt, 200)),
            devicePixelRatio: CGFloat(max(devicePixelRatio, 1.0)),
            preferredBaseWidth: Int(preferredBaseWidth),
            deviceKind: normalizedKind,
            targetWindowID: targetWindowID,
            heightOverflowPolicy: heightOverflowPolicy,
            deferRestoreUntilDisconnect: deferRestoreUntilDisconnect,
            disconnectGraceSecs: effectiveGrace
        )
        let prevSpec = activeSpec
        activeSpec = spec

        if targetWindowID != 0 {
            cancelSwitchRestore(for: targetWindowID)
        }

        // Handle previously placed windows that are no longer the active target window
        let staleIDs = placedRecords.keys.filter { $0 != targetWindowID }
        if !deferRestoreUntilDisconnect {
            for oldID in staleIDs {
                scheduleDebouncedSwitchRestore(for: oldID, delaySeconds: 1.5)
            }
        } else {
            for oldID in staleIDs {
                cancelSwitchRestore(for: oldID)
            }
        }

        guard targetWindowID != 0, !MultiWindowCaptureManager.isDesktopWindow(targetWindowID) else {
            return
        }
        guard AXIsProcessTrusted() else {
            OpenUULogger.shared.warn("MOBILE_VP", "Accessibility permission missing; cannot fit window \(targetWindowID)")
            return
        }

        await fitTargetWindow(spec: spec, prevSpec: prevSpec, fontZoomDelta: Int(fontZoomDelta))
    }

    /// Re-applies fitting when a newly launched app's primary window first surfaces while Snug Window Fit is active.
    func fitNewlyAdoptedWindowIfNeeded(windowID: UInt32) async {
        guard var spec = activeSpec, spec.enabled, windowID != 0, !MultiWindowCaptureManager.isDesktopWindow(windowID) else {
            return
        }
        if spec.targetWindowID == 0 || spec.targetWindowID == windowID {
            spec.targetWindowID = windowID
            activeSpec = spec
            cancelSwitchRestore(for: windowID)
            await fitTargetWindow(spec: spec, prevSpec: nil, fontZoomDelta: 0)
        }
    }

    /// Computes CoreGraphics top-left coordinate `visibleFrame` for the screen currently hosting `windowFrame`.
    /// Never moves the window onto another screen or virtual display.
    private static func inPlaceScreenWorkArea(for windowFrame: CGRect) -> CGRect {
        let screens = NSScreen.screens
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let primaryHeight = screens.first?.frame.height ?? mainBounds.height

        var bestVisibleCG: CGRect?
        var bestArea: CGFloat = -1
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)

        for screen in screens {
            let sf = screen.frame
            let vf = screen.visibleFrame
            let cgFull = CGRect(x: sf.minX, y: primaryHeight - sf.maxY, width: sf.width, height: sf.height)
            let cgVis = CGRect(x: vf.minX, y: primaryHeight - vf.maxY, width: vf.width, height: vf.height)

            let inter = cgFull.intersection(windowFrame)
            let area = inter.isNull ? 0 : (inter.width * inter.height)
            let bonus: CGFloat = cgFull.contains(center) ? 1_000_000 : 0
            if area + bonus > bestArea {
                bestArea = area + bonus
                bestVisibleCG = cgVis
            }
        }

        let chosen = bestVisibleCG ?? CGRect(
            x: mainBounds.minX,
            y: mainBounds.minY + 28,
            width: mainBounds.width,
            height: max(360, mainBounds.height - 80)
        )
        return chosen.insetBy(dx: 6, dy: 6)
    }

    private func fitTargetWindow(spec: ActiveSpec, prevSpec: ActiveSpec?, fontZoomDelta: Int) async {
        let winID = CGWindowID(spec.targetWindowID)
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], winID) as? [[String: Any]])?.first,
              let pidNum = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              pidNum > 0 else {
            return
        }
        let pid = pid_t(pidNum)
        let cgRect = (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        guard let axWin = AXWindowLookup.find(pid: pid, windowID: winID, frame: cgRect) else {
            return
        }

        let runningApp = NSRunningApplication(processIdentifier: pid)
        let bundleID = runningApp?.bundleIdentifier ?? ""
        let title = AXWindowLookup.title(of: axWin) ?? (info[kCGWindowName as String] as? String) ?? ""

        // 1. Capture & persist original desktop frame BEFORE any mutation
        var record: PlacedMobileWindowRecord
        if var existing = placedRecords[spec.targetWindowID] {
            // Detect if Host user manually dragged/resized the window while placed
            if existing.hasPlacedGeometry == true,
               existing.userOverridden != true,
               !AXWindowLookup.isMinimized(axWin),
               !AXWindowLookup.isFullScreen(axWin),
               let live = AXWindowLookup.frame(of: axWin),
               (abs(live.width - existing.placedWidth) > 28 || abs(live.height - existing.placedHeight) > 28) {
                existing.userOverridden = true
                placedRecords[spec.targetWindowID] = existing
                saveLedger()
                OpenUULogger.shared.info("MOBILE_VP", "detected host user manual resize on window \(spec.targetWindowID); yielding layout control")
            }
            record = existing
        } else {
            let wasMin = AXWindowLookup.isMinimized(axWin)
            let wasFS = AXWindowLookup.isFullScreen(axWin)
            if wasMin {
                AXWindowLookup.unminimize(axWin)
                try? await Task.sleep(for: .milliseconds(140))
            }
            // Do NOT force-exit macOS native Full Screen Space; keep open windows calmly on their own screen/Space.
            var origFrame = AXWindowLookup.frame(of: axWin) ?? cgRect ?? CGRect(x: 120, y: 100, width: 1024, height: 720)
            var inheritedZoom = 0
            if let owed = leftBehindByBundle[bundleID],
               abs(origFrame.width - owed.placedWidth) < 8 && abs(origFrame.height - owed.placedHeight) < 8 {
                origFrame = owed.originalFrame
                inheritedZoom = owed.appliedZoomSteps
                leftBehindByBundle.removeValue(forKey: bundleID)
            }
            record = PlacedMobileWindowRecord(
                windowID: spec.targetWindowID,
                pid: pid,
                bundleID: bundleID,
                title: title,
                originalX: origFrame.origin.x,
                originalY: origFrame.origin.y,
                originalWidth: origFrame.size.width,
                originalHeight: origFrame.size.height,
                wasFullScreen: wasFS,
                wasMinimized: wasMin,
                appliedZoomSteps: inheritedZoom,
                placedWidth: origFrame.size.width,
                placedHeight: origFrame.size.height,
                hasPlacedGeometry: false,
                userOverridden: false,
                updatedAtEpochSec: Int64(Date().timeIntervalSince1970)
            )
            placedRecords[spec.targetWindowID] = record
            guard saveLedger() else {
                placedRecords.removeValue(forKey: spec.targetWindowID)
                return
            }
        }

        // 2. Resize window IN PLACE on its current physical screen (unless native Full Screen or manually overridden)
        let isCurrentlyFullScreen = AXWindowLookup.isFullScreen(axWin)
        let geometryUnchanged = prevSpec != nil
            && prevSpec?.targetWindowID == spec.targetWindowID
            && abs((prevSpec?.canvasWidthPt ?? 0) - spec.canvasWidthPt) < 2
            && abs((prevSpec?.canvasHeightPt ?? 0) - spec.canvasHeightPt) < 2
            && prevSpec?.preferredBaseWidth == spec.preferredBaseWidth
            && prevSpec?.heightOverflowPolicy == spec.heightOverflowPolicy
            && record.hasPlacedGeometry == true

        if !geometryUnchanged && !isCurrentlyFullScreen && record.userOverridden != true {
            let liveFrame = AXWindowLookup.frame(of: axWin) ?? record.originalFrame
            let workArea = Self.inPlaceScreenWorkArea(for: liveFrame)
            let availW = max(300, workArea.width)
            let availH = max(300, workArea.height)

            let ratio = min(max(Double(spec.canvasHeightPt / max(spec.canvasWidthPt, 1)), 0.36), 2.25)
            let baseLogicalW: CGFloat
            if spec.preferredBaseWidth > 0 {
                baseLogicalW = CGFloat(min(max(spec.preferredBaseWidth, 300), 1920))
            } else if spec.deviceKind == "tablet" {
                baseLogicalW = max(640, (spec.canvasWidthPt / 1.24).rounded())
            } else {
                baseLogicalW = ratio >= 1.0 ? 430 : max(760, CGFloat((430.0 / ratio).rounded()))
            }

            var targetW = min(availW, max(300, baseLogicalW))
            var targetH = CGFloat((Double(targetW) * ratio).rounded())
            if targetH > availH {
                targetH = availH
                if spec.heightOverflowPolicy == 0 {
                    // Proportional fit to screen height so phone canvas stays 0-black-bar 1:1 aspect
                    targetW = min(availW, max(300, CGFloat((Double(targetH) / ratio).rounded())))
                }
            }

            let anchorFrame = record.originalFrame
            let clampOrigin = { (w: CGFloat, h: CGFloat) -> CGPoint in
                let x = min(max(anchorFrame.midX - w * 0.5, workArea.minX), max(workArea.minX, workArea.maxX - w))
                let y = min(max(anchorFrame.minY, workArea.minY), max(workArea.minY, workArea.maxY - h))
                return CGPoint(x: x.rounded(), y: y.rounded())
            }

            let targetSize = CGSize(width: targetW, height: targetH)
            let targetOrigin = clampOrigin(targetW, targetH)
            _ = AXWindowLookup.setSize(axWin, targetSize)
            _ = AXWindowLookup.setPosition(axWin, targetOrigin)
            _ = AXWindowLookup.setSize(axWin, targetSize)

            // Single-pass min-width fallback: if app enforced a wider minimum width, grow height proportionally up to availH
            if spec.heightOverflowPolicy == 0,
               let actual = AXWindowLookup.frame(of: axWin)?.size,
               actual.width > targetW + 8 {
                let promotedH = min(availH, CGFloat((Double(actual.width) * ratio).rounded()))
                if promotedH > actual.height + 6 {
                    let promotedSize = CGSize(width: actual.width, height: promotedH)
                    let promotedOrigin = clampOrigin(actual.width, promotedH)
                    _ = AXWindowLookup.setPosition(axWin, promotedOrigin)
                    _ = AXWindowLookup.setSize(axWin, promotedSize)
                }
            }

            if let settled = AXWindowLookup.frame(of: axWin) {
                record.placedWidth = settled.width
                record.placedHeight = settled.height
                record.hasPlacedGeometry = true
                record.updatedAtEpochSec = Int64(Date().timeIntervalSince1970)
                placedRecords[spec.targetWindowID] = record
                saveLedger()
            }
        }

        // 3. Apply or adjust terminal/code-editor font zoom (`⌘+` / `⌘-`)
        if MobileZoomBook.isZoomable(bundleID) {
            var desiredTotal = zoomBook.targetSteps(for: bundleID, deviceKind: spec.deviceKind)
            if fontZoomDelta != 0 {
                desiredTotal = min(
                    max(record.appliedZoomSteps + fontZoomDelta, MobileZoomBook.stepRange.lowerBound),
                    MobileZoomBook.stepRange.upperBound
                )
                zoomBook.recordSteps(desiredTotal, for: bundleID, deviceKind: spec.deviceKind)
                saveZoomBook()
            }
            let diff = desiredTotal - record.appliedZoomSteps
            if diff != 0 {
                AXWindowLookup.activateProcess(pid, windowID: winID)
                AXWindowLookup.raise(axWin)
                try? await Task.sleep(for: .milliseconds(45))
                sendFontZoomSteps(diff, toPID: pid)
                record.appliedZoomSteps = desiredTotal
                record.updatedAtEpochSec = Int64(Date().timeIntervalSince1970)
                placedRecords[spec.targetWindowID] = record
                saveLedger()
            }
        }

        onWindowFitted?(spec.targetWindowID)
    }

    @discardableResult
    private func restoreSingleRecord(_ rec: PlacedMobileWindowRecord) -> Bool {
        let winID = CGWindowID(rec.windowID)
        let liveBounds = AXWindowLookup.cgBounds(of: winID)
        guard let axWin = AXWindowLookup.find(pid: rec.pid, windowID: winID, frame: liveBounds) else {
            return false
        }

        if rec.appliedZoomSteps != 0 {
            AXWindowLookup.activateProcess(rec.pid, windowID: winID)
            AXWindowLookup.raise(axWin)
            sendFontZoomSteps(-rec.appliedZoomSteps, toPID: rec.pid)
        }

        // Respect manual host user resize override: do not clobber geometry if user dragged window on Mac
        var userResizedNow = (rec.userOverridden == true)
        if !userResizedNow,
           rec.hasPlacedGeometry == true,
           !AXWindowLookup.isMinimized(axWin),
           !AXWindowLookup.isFullScreen(axWin),
           let live = AXWindowLookup.frame(of: axWin),
           (abs(live.width - rec.placedWidth) > 28 || abs(live.height - rec.placedHeight) > 28) {
            userResizedNow = true
        }

        if !userResizedNow && !rec.wasFullScreen && !AXWindowLookup.isFullScreen(axWin) {
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            let physical = VirtualDisplayManager.physicalDisplayBounds(excluding: virtualDisplayManager.displayID)
            let orig = rec.originalFrame
            let origCenter = CGPoint(x: orig.midX, y: orig.midY)
            let targetOrigin: CGPoint
            if physical.isEmpty || physical.contains(where: { $0.contains(origCenter) }) {
                targetOrigin = orig.origin
            } else {
                targetOrigin = CGPoint(
                    x: mainBounds.minX + max(40, (mainBounds.width - orig.width) * 0.5),
                    y: mainBounds.minY + max(48, (mainBounds.height - orig.height) * 0.5)
                )
            }

            if rec.hasPlacedGeometry == true {
                _ = AXWindowLookup.setSize(axWin, orig.size)
                _ = AXWindowLookup.setPosition(axWin, targetOrigin)
                _ = AXWindowLookup.setSize(axWin, orig.size)
            }
        }

        if rec.wasMinimized && !userResizedNow {
            AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        }
        return true
    }

    private func sendFontZoomSteps(_ steps: Int, toPID pid: pid_t) {
        guard steps != 0 else { return }
        let keyCode: CGKeyCode = steps > 0 ? 24 /* '=' / '+' */ : 27 /* '-' */
        let count = min(abs(steps), 12)
        for _ in 0..<count {
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.postToPid(pid)
                usleep(16_000)
                up.postToPid(pid)
                usleep(22_000)
            }
        }
    }
}
