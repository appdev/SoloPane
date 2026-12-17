import AppKit
import Foundation
import UniformTypeIdentifiers

private final class HoverIconButton: NSButton {
    private var trackingArea: NSTrackingArea?
    var normalTint: NSColor = .secondaryLabelColor
    var hoverTint: NSColor = .labelColor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        contentTintColor = hoverTint
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        contentTintColor = normalTint
    }
}

/// Finder-style floating copy progress panel shown on the receiving Mac when a remote
/// clipboard file placeholder is pasted into a target folder.
@MainActor
final class ClipboardFileProgressWindowController {
    static let shared = ClipboardFileProgressWindowController()

    /// Optional display ID of the actively captured/virtual display so the panel appears
    /// on the screen being streamed in multi-display or virtual-display setups.
    var preferredDisplayID: CGDirectDisplayID = 0

    private var panel: NSPanel?
    private var iconView: NSImageView?
    private var titleLabel: NSTextField?
    private var detailLabel: NSTextField?
    private var progressBar: NSProgressIndicator?
    private var cancelButton: HoverIconButton?

    private var activeTaskID: String?
    private var totalFiles: Int = 0
    private var totalBytes: UInt64 = 0
    private var perBlobReceived: [String: UInt64] = [:]
    private var perBlobTotal: [String: UInt64] = [:]
    private var primaryFilename: String = ""
    private var destinationName: String = ""
    private var speedSamples: [(time: CFAbsoluteTime, bytes: UInt64)] = []
    private var isInErrorState: Bool = false
    private var onCancelHandler: (() -> Void)?

    private init() {}

    func show(
        taskID: String,
        destinationFolderName: String,
        items: [(blobID: String, name: String, size: UInt64)],
        onCancel: @escaping () -> Void
    ) {
        activeTaskID = taskID
        isInErrorState = false
        destinationName = destinationFolderName.isEmpty ? "Finder" : destinationFolderName
        totalFiles = items.count
        totalBytes = items.reduce(0) { $0 + $1.size }
        perBlobReceived = Dictionary(items.map { ($0.blobID, 0) }, uniquingKeysWith: { first, _ in first })
        perBlobTotal = Dictionary(items.map { ($0.blobID, $0.size) }, uniquingKeysWith: { first, _ in first })
        primaryFilename = items.first?.name ?? "file"
        speedSamples.removeAll()
        onCancelHandler = onCancel

        ensurePanel()
        updateIcon(for: primaryFilename)
        cancelButton?.toolTip = L10n.t("clip.copy.cancel_tooltip")
        cancelButton?.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("clip.copy.cancel_tooltip"))
        updateUI()

        if let panel {
            if !panel.isVisible {
                positionPanel(panel)
            }
            panel.orderFront(nil)
        }
    }

    /// Appends another file belonging to the same active task without resetting existing progress or speed samples.
    func appendItem(taskID: String, item: (blobID: String, name: String, size: UInt64)) {
        guard activeTaskID == taskID, !isInErrorState else { return }
        guard perBlobTotal[item.blobID] == nil else { return }
        perBlobReceived[item.blobID] = 0
        perBlobTotal[item.blobID] = item.size
        totalFiles = perBlobTotal.count
        totalBytes = perBlobTotal.values.reduce(0, +)
        updateUI()
    }

    /// Displays an error directly even before a transfer task has started (e.g. folder permission denied).
    func showStandaloneError(filename: String, destinationFolderName: String, reason: String) {
        activeTaskID = UUID().uuidString
        isInErrorState = true
        onCancelHandler = nil
        primaryFilename = filename.isEmpty ? "file" : filename
        destinationName = destinationFolderName.isEmpty ? "Finder" : destinationFolderName
        perBlobReceived.removeAll()
        perBlobTotal.removeAll()
        speedSamples.removeAll()

        ensurePanel()
        updateIcon(for: primaryFilename)
        progressBar?.stopAnimation(nil)
        progressBar?.isIndeterminate = false
        progressBar?.doubleValue = 0
        titleLabel?.stringValue = L10n.f("clip.copy.failed_title", primaryFilename)
        detailLabel?.stringValue = reason
        cancelButton?.toolTip = L10n.t("clip.copy.close_tooltip")
        cancelButton?.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("clip.copy.close_tooltip"))

        if let panel {
            if !panel.isVisible {
                positionPanel(panel)
            }
            panel.orderFront(nil)
        }
    }

    func updateProgress(blobID: String, filename: String?, receivedBytes: UInt64, totalBytes itemTotal: UInt64) {
        guard activeTaskID != nil, !isInErrorState else { return }
        guard perBlobTotal[blobID] != nil || perBlobReceived[blobID] != nil else { return }

        perBlobReceived[blobID] = receivedBytes
        if itemTotal > 0 {
            perBlobTotal[blobID] = itemTotal
            totalBytes = perBlobTotal.values.reduce(0, +)
        }
        if let filename, !filename.isEmpty {
            primaryFilename = filename
        }

        let now = CFAbsoluteTimeGetCurrent()
        let received = perBlobReceived.values.reduce(0, +)
        speedSamples.append((time: now, bytes: received))
        let cutoff = now - 2.0
        while speedSamples.count > 2, let first = speedSamples.first, first.time < cutoff {
            speedSamples.removeFirst()
        }
        updateUI()
    }

    func markBlobCompleted(blobID: String) {
        guard activeTaskID != nil, !isInErrorState else { return }
        if let tot = perBlobTotal[blobID] {
            perBlobReceived[blobID] = tot
        }
        updateUI()
    }

    /// Keeps the panel open on failure so the user can read the error and dismiss it explicitly.
    func showFailure(taskID: String? = nil, reason: String? = nil) {
        if let taskID, let active = activeTaskID, taskID != active {
            return
        }
        guard activeTaskID != nil else { return }
        isInErrorState = true
        onCancelHandler = nil

        progressBar?.stopAnimation(nil)
        progressBar?.isIndeterminate = false
        titleLabel?.stringValue = L10n.f("clip.copy.failed_title", primaryFilename)
        detailLabel?.stringValue = (reason?.isEmpty == false ? reason! : L10n.t("clip.copy.failed_generic"))
        cancelButton?.toolTip = L10n.t("clip.copy.close_tooltip")
        cancelButton?.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("clip.copy.close_tooltip"))
    }

    func finishAndClose(taskID: String? = nil) {
        if let taskID, let active = activeTaskID, taskID != active {
            return
        }
        activeTaskID = nil
        isInErrorState = false
        onCancelHandler = nil
        perBlobReceived.removeAll()
        perBlobTotal.removeAll()
        speedSamples.removeAll()
        panel?.orderOut(nil)
    }

    @objc private func handleCancelClicked() {
        if isInErrorState {
            finishAndClose()
            return
        }
        let cancel = onCancelHandler
        finishAndClose()
        cancel?()
    }

    private func ensurePanel() {
        if panel != nil { return }

        let width: CGFloat = 430
        let height: CGFloat = 104
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.title = ""
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.standardWindowButton(.closeButton)?.isEnabled = false
        p.standardWindowButton(.zoomButton)?.isEnabled = false
        p.standardWindowButton(.miniaturizeButton)?.isEnabled = false

        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active

        let icon = NSImageView(frame: NSRect(x: 18, y: 20, width: 38, height: 38))
        icon.imageScaling = .scaleProportionallyUpOrDown
        root.addSubview(icon)

        let title = NSTextField(labelWithString: "")
        title.frame = NSRect(x: 68, y: 48, width: width - 114, height: 18)
        title.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingMiddle
        root.addSubview(title)

        let bar = NSProgressIndicator(frame: NSRect(x: 68, y: 30, width: width - 118, height: 12))
        bar.style = .bar
        bar.isIndeterminate = true
        bar.minValue = 0
        bar.maxValue = 1
        bar.controlSize = .small
        root.addSubview(bar)

        let detail = NSTextField(labelWithString: "")
        detail.frame = NSRect(x: 68, y: 11, width: width - 114, height: 15)
        detail.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        root.addSubview(detail)

        let btn = HoverIconButton(frame: NSRect(x: width - 38, y: 24, width: 22, height: 22))
        btn.bezelStyle = .regularSquare
        btn.isBordered = false
        btn.contentTintColor = btn.normalTint
        btn.target = self
        btn.action = #selector(handleCancelClicked)
        root.addSubview(btn)

        p.contentView = root
        self.panel = p
        self.iconView = icon
        self.titleLabel = title
        self.progressBar = bar
        self.detailLabel = detail
        self.cancelButton = btn
    }

    private func targetScreen() -> NSScreen? {
        if preferredDisplayID != 0 {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   CGDirectDisplayID(num.uint32Value) == preferredDisplayID {
                    return screen
                }
            }
        }
        let mouse = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return underMouse
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func positionPanel(_ panel: NSPanel) {
        let vf = targetScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let x = vf.midX - panel.frame.width / 2
        let y = vf.midY + vf.height * 0.14
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func updateIcon(for filename: String) {
        let ext = (filename as NSString).pathExtension
        let type = ext.isEmpty ? UTType.data : (UTType(filenameExtension: ext) ?? .data)
        iconView?.image = NSWorkspace.shared.icon(for: type)
    }

    private func currentSlidingWindowBytesPerSecond() -> Double? {
        guard speedSamples.count >= 2,
              let first = speedSamples.first,
              let last = speedSamples.last else {
            return nil
        }
        let dt = last.time - first.time
        guard dt >= 0.25, last.bytes >= first.bytes else { return nil }
        return Double(last.bytes - first.bytes) / dt
    }

    private func updateUI() {
        if totalFiles <= 1 {
            titleLabel?.stringValue = L10n.f("clip.copy.title_single_to", primaryFilename, destinationName)
        } else {
            titleLabel?.stringValue = L10n.f("clip.copy.title_multi_to", totalFiles, destinationName)
        }

        let received = perBlobReceived.values.reduce(0, +)
        if totalBytes > 0 && received > 0 {
            let ratio = min(1.0, Double(received) / Double(totalBytes))
            if progressBar?.isIndeterminate == true {
                progressBar?.stopAnimation(nil)
                progressBar?.isIndeterminate = false
            }
            progressBar?.doubleValue = ratio
        } else {
            if progressBar?.isIndeterminate == false {
                progressBar?.isIndeterminate = true
            }
            progressBar?.startAnimation(nil)
        }

        if received == 0 {
            detailLabel?.stringValue = L10n.f("clip.copy.preparing", Self.formatBytes(totalBytes))
            return
        }

        var parts = ["\(Self.formatBytes(received)) / \(Self.formatBytes(totalBytes))"]
        if let bps = currentSlidingWindowBytesPerSecond(), bps > 1 {
            parts.append("\(Self.formatBytes(UInt64(bps)))/s")
            if totalBytes > received {
                let remainingSecs = Double(totalBytes - received) / bps
                if remainingSecs < 60 {
                    parts.append(L10n.f("clip.copy.remaining_sec", max(1, Int(ceil(remainingSecs)))))
                } else {
                    parts.append(L10n.f("clip.copy.remaining_min", max(1, Int(ceil(remainingSecs / 60.0)))))
                }
            }
        }
        detailLabel?.stringValue = parts.joined(separator: " · ")
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        fmt.countStyle = .file
        return fmt.string(fromByteCount: Int64(bytes))
    }
}
