import AppKit
import CryptoKit
import Foundation
import ImageIO

struct ClipboardFileOfferItem: Codable, Sendable, Equatable {
    let blob_id: String
    let name: String
    let size: UInt64
}

struct ClipboardFileErrorPayload: Codable, Sendable {
    let code: String
    let detail: String
}

/// Mirror payload sent from the receiving peer back to the sending peer so window-only
/// controllers (which do not stream the host's own floating panels) can render the same
/// native copy progress window locally and cancel the transfer remotely.
struct ClipboardFileProgressMirrorPayload: Codable, Sendable {
    let phase: String // "show" | "append" | "progress" | "blob_done" | "failed" | "closed" | "standalone_error"
    let task_id: String
    let offer_id: String
    let dest_folder: String?
    let blob_id: String?
    let name: String?
    let received: UInt64?
    let total: UInt64?
    let error_code: String?
    let error_detail: String?
}

private struct LocalClipboardFileEntry {
    let blobID: String
    let url: URL
    let expectedSize: UInt64
    let expectedMtime: TimeInterval
}

private struct ActivePlaceholderPasteTask {
    let taskID: String
    let offerID: String
    let offerHash: String
    let destinationFolderName: String
    var itemsByBlobID: [String: ClipboardFileOfferItem] = [:]
    var destinationsByBlobID: [String: [URL]] = [:]
    var completedBlobIDs: Set<String> = []
    var receivedAnyProgress: Bool = false
    var failed: Bool = false
    var cancelled: Bool = false

    var allCompleted: Bool {
        !destinationsByBlobID.isEmpty && destinationsByBlobID.keys.allSatisfy { completedBlobIDs.contains($0) }
    }
}

/// Bidirectional macOS clipboard synchronizer (UTF-8 text, PNG/JPEG images, and regular files).
/// Uses TTL-based echo guards, content fingerprinting, and canonical decoded pixel hashes to
/// prevent ping-pong loops across third-party clipboard managers without blocking repeated copies.
@MainActor
final class ClipboardSyncManager {
    static let fileOfferMimeType = "application/x-openuu-file-offer"
    static let filePullMimeType = "application/x-openuu-file-pull"
    static let fileErrorMimeType = "application/x-openuu-file-error"
    static let fileProgressMimeType = "application/x-openuu-file-progress"
    static let fileCancelMimeType = "application/x-openuu-file-cancel"

    var isEnabled: Bool = true
    var onSendText: ((_ hash: String, _ text: String) -> Void)?
    var onSendImage: ((_ hash: String, _ mimeType: String, _ data: Data) -> Void)?
    var onSendFiles: ((_ urls: [URL]) -> Void)?
    var onSendFileOffer: ((_ hash: String, _ offerID: String, _ items: [ClipboardFileOfferItem], _ urls: [URL]) -> Void)?
    /// Returns true if the pull request was dispatched to an active peer bridge.
    var onPullRemoteFiles: ((_ offerID: String, _ blobIDs: [String]) -> Bool)?
    var onCancelRemoteFilePull: ((_ blobID: String) -> Void)?
    /// Sends receiving-side paste progress back to the source peer for window-mode mirror display.
    var onEmitPasteProgressMirror: ((_ offerID: String, _ payload: ClipboardFileProgressMirrorPayload) -> Void)?
    /// Sends a cancel request from a mirrored progress panel back to the receiving peer.
    var onRequestCancelMirroredTask: ((_ taskID: String) -> Void)?
    var onStatusLog: ((String) -> Void)?

    private actor ClipboardWorker {
        func run<T: Sendable>(_ work: @Sendable () -> T) -> T { work() }
    }

    private let worker = ClipboardWorker()
    private let pasteboard: NSPasteboard
    private var pollTimer: Timer?
    private var isRunning = false
    private var backgroundActivity: NSObjectProtocol?
    private var lastObservedChangeCount: Int
    private var ignoredChangeCount: Int?
    private struct PeerClipboardState {
        var connectedAtGeneration: Int64 = 0
        var directUpdatedGeneration: Int64 = 0
        var directHash: String?
        var directImagePixelHash: String?
    }
    private var peerStates: [ObjectIdentifier: PeerClipboardState] = [:]
    private var stateGeneration: Int64 = 0
    private var lastBroadcastGeneration: Int64 = 0
    private var lastBroadcastHash: String?
    private var lastBroadcastImagePixelHash: String?
    /// Tracks the last `changeCount` for which file hashes were computed, along with per-file `(size, mtime)`
    /// stat snapshots so modified files invalidate the cache without re-reading file contents on every `⌘V`.
    private var cachedFileHashes: (
        changeCount: Int,
        urls: [URL],
        fileStats: [(url: URL, size: UInt64, mtime: TimeInterval)],
        idHash: String,
        candidateHashes: [String],
        isClipboardCacheImage: Bool
    )?
    /// Only the current local clipboard file offer may be pulled; cleared as soon as clipboard changes.
    private var currentLocalOffer: (offerID: String, hash: String, items: [ClipboardFileOfferItem], entries: [LocalClipboardFileEntry])?
    /// Active remote file offer metadata registered via xattr-tagged placeholders on `NSPasteboard.general`.
    private var activeRemoteOffer: (offerID: String, hash: String, itemsByBlobID: [String: ClipboardFileOfferItem])?
    /// Tracks all blobIDs that ever belonged to a lazy offer so late/cancelled arrivals never overwrite the clipboard.
    private var knownLazyOfferBlobIDs: Set<String> = []
    private var knownLazyOfferBlobOrder: [String] = []
    /// Active paste transfer triggered when FSEvents detects a pasted placeholder in its target folder.
    private var activePasteTask: ActivePlaceholderPasteTask?
    /// Active mirrored task ID displayed locally on the sender when controlling a remote single window.
    private var activeMirroredTaskID: String?
    private var prepareTimeoutTask: Task<Void, Never>?
    private let placeholderWatcher = ClipboardPlaceholderWatcher()
    /// Short-lived TTL echo guards preventing third-party clipboard managers from bouncing just-synced
    /// items back and forth while still allowing users to re-copy the same item later.
    private var recentReceivedHashes: [String: CFAbsoluteTime] = [:]
    private var recentSentHashes: [String: CFAbsoluteTime] = [:]
    private var lastAppliedHashes: Set<String> = []
    private var postApplyCooldownUntil: CFAbsoluteTime = 0
    private var lastAppliedWasImage: Bool = false

    private static let echoGuardTTL: CFAbsoluteTime = 4.0
    private static let concealedTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
    ]
    nonisolated private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "webp", "heic", "bmp", "gif",
    ]
    private static let maxTextBytes = 2 * 1024 * 1024     // 2 MiB
    nonisolated private static let maxImageBytes = 12 * 1024 * 1024   // 12 MiB
    nonisolated private static let pngToJpegThreshold = 5 * 1024 * 1024

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.lastObservedChangeCount = pasteboard.changeCount
        placeholderWatcher.onPlaceholderPasted = { [weak self] meta, destURL in
            Task { @MainActor [weak self] in
                self?.handlePlaceholderPasted(meta: meta, destinationURL: destURL)
            }
        }
        placeholderWatcher.onPermissionDenied = { [weak self] filename, folderName in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reason = L10n.f("clip.copy.err_permission_denied", folderName)
                if let task = self.activePasteTask, !task.failed, !task.cancelled, !task.allCompleted {
                    // Do not clobber an active transfer panel; surface via status log instead.
                    OpenUULogger.shared.warn("CLIP", "permission denied for \(folderName)/\(filename) while another copy is active")
                    self.onStatusLog?(reason)
                    return
                }
                ClipboardFileProgressWindowController.shared.showStandaloneError(
                    filename: filename,
                    destinationFolderName: folderName,
                    reason: reason
                )
                if let activeOfferID = self.activeRemoteOffer?.offerID {
                    self.onEmitPasteProgressMirror?(activeOfferID, ClipboardFileProgressMirrorPayload(
                        phase: "standalone_error",
                        task_id: UUID().uuidString,
                        offer_id: activeOfferID,
                        dest_folder: folderName,
                        blob_id: nil,
                        name: filename,
                        received: nil,
                        total: nil,
                        error_code: "permission_denied",
                        error_detail: folderName
                    ))
                }
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        if backgroundActivity == nil {
            backgroundActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "OpenUU bidirectional clipboard synchronization"
            )
        }
        lastObservedChangeCount = pasteboard.changeCount
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkLocalPasteboardIfChanged()
            }
        }
    }

    func stop() {
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
        if let act = backgroundActivity {
            ProcessInfo.processInfo.endActivity(act)
            backgroundActivity = nil
        }
        recentReceivedHashes.removeAll()
        recentSentHashes.removeAll()
        lastAppliedHashes.removeAll()
        peerStates.removeAll()
        lastBroadcastGeneration = 0
        lastBroadcastHash = nil
        lastBroadcastImagePixelHash = nil
        cachedFileHashes = nil
        currentLocalOffer = nil
        activeRemoteOffer = nil
        knownLazyOfferBlobIDs.removeAll()
        knownLazyOfferBlobOrder.removeAll()
        cancelActivePasteTask()
        if let mirroredID = activeMirroredTaskID {
            ClipboardFileProgressWindowController.shared.finishAndClose(taskID: mirroredID)
            activeMirroredTaskID = nil
        }
        placeholderWatcher.stopWatchingAndCleanup()
        postApplyCooldownUntil = 0
        lastAppliedWasImage = false
    }

    enum LocalOfferResolveResult {
        case ok([(blobID: String, url: URL)])
        case unavailable(code: String, detail: String)
    }

    /// Resolves and validates local files for a peer's on-demand `file-pull` request.
    /// Rejects expired offers or files modified since the offer was created.
    func resolveLocalOfferFiles(offerID: String, requestedBlobIDs: [String]) -> LocalOfferResolveResult {
        guard let current = currentLocalOffer, current.offerID == offerID else {
            return .unavailable(code: "offer_expired", detail: "")
        }
        let wanted = Set(requestedBlobIDs)
        let selected = requestedBlobIDs.isEmpty
            ? current.entries
            : current.entries.filter { wanted.contains($0.blobID) }
        guard !selected.isEmpty else {
            return .unavailable(code: "offer_expired", detail: "")
        }

        let fm = FileManager.default
        var resolved: [(blobID: String, url: URL)] = []
        for entry in selected {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.url.path, isDirectory: &isDir), !isDir.boolValue,
                  let attrs = try? fm.attributesOfItem(atPath: entry.url.path) else {
                return .unavailable(code: "file_missing", detail: entry.url.lastPathComponent)
            }
            let currentSize = (attrs[.size] as? UInt64) ?? 0
            let currentMtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            if currentSize != entry.expectedSize || abs(currentMtime - entry.expectedMtime) > 1.0 {
                return .unavailable(code: "file_changed", detail: entry.url.lastPathComponent)
            }
            resolved.append((blobID: entry.blobID, url: entry.url))
        }
        return .ok(resolved)
    }

    private func recordKnownLazyBlobIDs(_ blobIDs: [String]) {
        for bid in blobIDs where !bid.isEmpty {
            if knownLazyOfferBlobIDs.insert(bid).inserted {
                knownLazyOfferBlobOrder.append(bid)
                if knownLazyOfferBlobOrder.count > 128 {
                    let evicted = knownLazyOfferBlobOrder.removeFirst()
                    knownLazyOfferBlobIDs.remove(evicted)
                }
            }
        }
    }

    /// Writes lightweight xattr-tagged placeholder files to `NSPasteboard.general` immediately
    /// without transferring file bytes. Finder pastes the placeholder instantaneously, FSEvents
    /// locates the target directory, and the actual file bytes are pulled directly into it.
    func applyRemoteClipboardFileOffer(hash: String, offerID: String, items: [ClipboardFileOfferItem], sourceBridge: OpenUUBridge? = nil) {
        guard isEnabled, !offerID.isEmpty, !items.isEmpty else { return }
        if !hash.isEmpty {
            if let sourceBridge {
                recordPeerHolds(sourceBridge, dataHash: hash, imagePixelHash: nil)
            }
            if hasActiveSent([hash]) {
                return
            }
            recordReceived([hash])
        }
        currentLocalOffer = nil
        recordKnownLazyBlobIDs(items.map(\.blob_id))

        let placeholderURLs = placeholderWatcher.preparePlaceholders(offerID: offerID, items: items)
        guard !placeholderURLs.isEmpty else { return }

        let byID = Dictionary(items.map { ($0.blob_id, $0) }, uniquingKeysWith: { first, _ in first })
        activeRemoteOffer = (offerID: offerID, hash: hash, itemsByBlobID: byID)

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(placeholderURLs as [NSURL])
        lastObservedChangeCount = pb.changeCount
        postApplyCooldownUntil = CFAbsoluteTimeGetCurrent() + 1.0
        lastAppliedWasImage = items.count == 1 && Self.isImageFile(URL(fileURLWithPath: items[0].name))

        let names = items.map(\.name).joined(separator: ", ")
        onStatusLog?(L10n.f("log.clipboard_synced_files", names))
    }

    private func handlePlaceholderPasted(meta: ClipboardPlaceholderMeta, destinationURL: URL) {
        guard let offer = activeRemoteOffer, offer.offerID == meta.offer_id,
              let item = offer.itemsByBlobID[meta.blob_id] else {
            return
        }

        let folderName = destinationURL.deletingLastPathComponent().lastPathComponent
        var needPull = true
        let taskID: String

        if var task = activePasteTask, task.offerID == meta.offer_id && !task.failed && !task.cancelled {
            taskID = task.taskID
            if var existingDests = task.destinationsByBlobID[meta.blob_id] {
                if !existingDests.contains(destinationURL) {
                    existingDests.append(destinationURL)
                    task.destinationsByBlobID[meta.blob_id] = existingDests
                    activePasteTask = task
                }
                // Already pulling this blobID; destination was queued to receive a copy on completion.
                needPull = false
            } else {
                task.itemsByBlobID[meta.blob_id] = item
                task.destinationsByBlobID[meta.blob_id] = [destinationURL]
                activePasteTask = task
                ClipboardFileProgressWindowController.shared.appendItem(
                    taskID: task.taskID,
                    item: (item.blob_id, item.name, item.size)
                )
                onEmitPasteProgressMirror?(offer.offerID, ClipboardFileProgressMirrorPayload(
                    phase: "append",
                    task_id: task.taskID,
                    offer_id: offer.offerID,
                    dest_folder: task.destinationFolderName,
                    blob_id: item.blob_id,
                    name: item.name,
                    received: 0,
                    total: item.size,
                    error_code: nil,
                    error_detail: nil
                ))
            }
        } else {
            cancelActivePasteTask()
            taskID = UUID().uuidString
            var task = ActivePlaceholderPasteTask(
                taskID: taskID,
                offerID: offer.offerID,
                offerHash: offer.hash,
                destinationFolderName: folderName
            )
            task.itemsByBlobID[meta.blob_id] = item
            task.destinationsByBlobID[meta.blob_id] = [destinationURL]
            activePasteTask = task
            ClipboardFileProgressWindowController.shared.show(
                taskID: taskID,
                destinationFolderName: folderName,
                items: [(item.blob_id, item.name, item.size)]
            ) { [weak self] in
                self?.cancelActivePasteTask()
            }
            onEmitPasteProgressMirror?(offer.offerID, ClipboardFileProgressMirrorPayload(
                phase: "show",
                task_id: taskID,
                offer_id: offer.offerID,
                dest_folder: folderName,
                blob_id: item.blob_id,
                name: item.name,
                received: 0,
                total: item.size,
                error_code: nil,
                error_detail: nil
            ))
            armPrepareTimeout(taskID: taskID, offerID: offer.offerID)
        }

        if needPull {
            let dispatched = onPullRemoteFiles?(meta.offer_id, [meta.blob_id]) ?? false
            if !dispatched {
                handleRemoteFilePullError(offerID: meta.offer_id, code: "peer_disconnected", detail: "")
            }
        }
    }

    private func armPrepareTimeout(taskID: String, offerID: String) {
        prepareTimeoutTask?.cancel()
        prepareTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, !Task.isCancelled else { return }
            guard let task = self.activePasteTask,
                  task.taskID == taskID,
                  !task.receivedAnyProgress,
                  !task.failed,
                  !task.cancelled else {
                return
            }
            self.handleRemoteFilePullError(offerID: offerID, code: "timeout", detail: "")
        }
    }

    func cancelActivePasteTaskIfMatching(taskID: String) {
        guard let task = activePasteTask, task.taskID == taskID else { return }
        cancelActivePasteTask()
    }

    /// Renders progress mirrored from a remote receiving peer (used when controlling in single-window mode
    /// where the host's own floating panel is outside the captured window stream).
    func applyMirroredProgress(_ payload: ClipboardFileProgressMirrorPayload, shouldDisplayPanel: Bool) {
        switch payload.phase {
        case "show":
            guard shouldDisplayPanel,
                  let blobID = payload.blob_id,
                  let name = payload.name else { return }
            activeMirroredTaskID = payload.task_id
            let tid = payload.task_id
            ClipboardFileProgressWindowController.shared.show(
                taskID: tid,
                destinationFolderName: payload.dest_folder ?? "Finder",
                items: [(blobID, name, payload.total ?? 0)]
            ) { [weak self] in
                self?.activeMirroredTaskID = nil
                self?.onRequestCancelMirroredTask?(tid)
            }
        case "append":
            guard shouldDisplayPanel,
                  activeMirroredTaskID == payload.task_id,
                  let blobID = payload.blob_id,
                  let name = payload.name else { return }
            ClipboardFileProgressWindowController.shared.appendItem(
                taskID: payload.task_id,
                item: (blobID, name, payload.total ?? 0)
            )
        case "progress":
            guard activeMirroredTaskID == payload.task_id,
                  let blobID = payload.blob_id else { return }
            ClipboardFileProgressWindowController.shared.updateProgress(
                blobID: blobID,
                filename: payload.name,
                receivedBytes: payload.received ?? 0,
                totalBytes: payload.total ?? 0
            )
        case "blob_done":
            guard activeMirroredTaskID == payload.task_id,
                  let blobID = payload.blob_id else { return }
            ClipboardFileProgressWindowController.shared.markBlobCompleted(blobID: blobID)
        case "failed":
            guard activeMirroredTaskID == payload.task_id else { return }
            let reason = Self.localizedPullError(
                code: payload.error_code ?? "generic",
                detail: payload.error_detail ?? ""
            )
            ClipboardFileProgressWindowController.shared.showFailure(taskID: payload.task_id, reason: reason)
            activeMirroredTaskID = nil
        case "standalone_error":
            guard shouldDisplayPanel, activeMirroredTaskID == nil else { return }
            let reason = Self.localizedPullError(
                code: payload.error_code ?? "generic",
                detail: payload.error_detail ?? ""
            )
            ClipboardFileProgressWindowController.shared.showStandaloneError(
                filename: payload.name ?? "file",
                destinationFolderName: payload.dest_folder ?? "Finder",
                reason: reason
            )
        case "closed":
            if activeMirroredTaskID == payload.task_id {
                ClipboardFileProgressWindowController.shared.finishAndClose(taskID: payload.task_id)
                activeMirroredTaskID = nil
            }
        default:
            break
        }
    }

    func failMirroredTaskOnDisconnect(taskID: String) {
        guard activeMirroredTaskID == taskID else { return }
        ClipboardFileProgressWindowController.shared.showFailure(
            taskID: taskID,
            reason: Self.localizedPullError(code: "peer_disconnected", detail: "")
        )
        activeMirroredTaskID = nil
    }

    private func cancelActivePasteTask() {
        prepareTimeoutTask?.cancel()
        prepareTimeoutTask = nil
        guard var task = activePasteTask else { return }
        task.cancelled = true
        let pending = task.destinationsByBlobID.keys.filter { !task.completedBlobIDs.contains($0) }
        for bid in pending {
            onCancelRemoteFilePull?(bid)
            for dest in task.destinationsByBlobID[bid] ?? [] {
                Self.removeZeroBytePlaceholderIfUnchanged(at: dest)
            }
        }
        onEmitPasteProgressMirror?(task.offerID, ClipboardFileProgressMirrorPayload(
            phase: "closed",
            task_id: task.taskID,
            offer_id: task.offerID,
            dest_folder: nil,
            blob_id: nil,
            name: nil,
            received: nil,
            total: nil,
            error_code: nil,
            error_detail: nil
        ))
        ClipboardFileProgressWindowController.shared.finishAndClose(taskID: task.taskID)
        activePasteTask = nil
    }

    /// Fails any active paste task whose source peer disconnected.
    func handlePeerDisconnected(forOfferIDs offerIDs: Set<String>) {
        guard !offerIDs.isEmpty else { return }
        if let activeOffer = activeRemoteOffer, offerIDs.contains(activeOffer.offerID) {
            activeRemoteOffer = nil
            placeholderWatcher.stopWatchingOnly()
        }
        if let task = activePasteTask, offerIDs.contains(task.offerID), !task.failed, !task.cancelled {
            handleRemoteFilePullError(offerID: task.offerID, code: "peer_disconnected", detail: "")
        }
    }

    /// Handles a peer-reported or local pull failure using a structured error code and keeps the
    /// progress window open so the user can read the localized reason.
    func handleRemoteFilePullError(offerID: String, code: String, detail: String) {
        guard var task = activePasteTask, task.offerID == offerID else { return }
        prepareTimeoutTask?.cancel()
        prepareTimeoutTask = nil
        task.failed = true
        for (bid, dests) in task.destinationsByBlobID where !task.completedBlobIDs.contains(bid) {
            for dest in dests {
                Self.removeZeroBytePlaceholderIfUnchanged(at: dest)
            }
        }
        activePasteTask = task
        ClipboardFileProgressWindowController.shared.showFailure(
            taskID: task.taskID,
            reason: Self.localizedPullError(code: code, detail: detail)
        )
        onEmitPasteProgressMirror?(task.offerID, ClipboardFileProgressMirrorPayload(
            phase: "failed",
            task_id: task.taskID,
            offer_id: task.offerID,
            dest_folder: task.destinationFolderName,
            blob_id: nil,
            name: nil,
            received: nil,
            total: nil,
            error_code: code,
            error_detail: detail
        ))
    }

    private static func localizedPullError(code: String, detail: String) -> String {
        switch code {
        case "offer_expired":
            return L10n.t("clip.copy.err_offer_expired")
        case "file_missing":
            return L10n.f("clip.copy.err_file_missing", detail)
        case "file_changed":
            return L10n.f("clip.copy.err_file_changed", detail)
        case "peer_disconnected":
            return L10n.t("clip.copy.err_peer_disconnected")
        case "timeout":
            return L10n.t("clip.copy.err_timeout")
        case "permission_denied":
            return L10n.f("clip.copy.err_permission_denied", detail)
        default:
            return L10n.t("clip.copy.failed_generic")
        }
    }

    /// Returns true if `blobID` belongs to any lazy offer (active, completed, failed, or cancelled).
    @discardableResult
    func handleRemoteFileTransferProgress(blobID: String, filename: String?, receivedBytes: UInt64, totalBytes: UInt64, state: UInt32) -> Bool {
        guard knownLazyOfferBlobIDs.contains(blobID) else {
            return false
        }
        guard var task = activePasteTask,
              task.destinationsByBlobID[blobID] != nil,
              !task.cancelled,
              !task.failed else {
            return true
        }
        if state == 3 {
            handleRemoteFilePullError(offerID: task.offerID, code: "generic", detail: "")
        } else {
            if !task.receivedAnyProgress && receivedBytes > 0 {
                task.receivedAnyProgress = true
                activePasteTask = task
                prepareTimeoutTask?.cancel()
                prepareTimeoutTask = nil
            }
            ClipboardFileProgressWindowController.shared.updateProgress(
                blobID: blobID,
                filename: filename,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes
            )
            onEmitPasteProgressMirror?(task.offerID, ClipboardFileProgressMirrorPayload(
                phase: "progress",
                task_id: task.taskID,
                offer_id: task.offerID,
                dest_folder: nil,
                blob_id: blobID,
                name: filename,
                received: receivedBytes,
                total: totalBytes,
                error_code: nil,
                error_detail: nil
            ))
        }
        return true
    }

    /// Returns true if `blobID` belongs to any lazy offer so late/cancelled arrivals never leak into
    /// `enqueueClipboardFile` and overwrite the user's clipboard.
    @discardableResult
    func handleRemoteFileBlobCompleted(blobID: String, url inboxURL: URL) -> Bool {
        guard knownLazyOfferBlobIDs.contains(blobID) else {
            return false
        }
        guard var task = activePasteTask,
              let destURLs = task.destinationsByBlobID[blobID],
              !destURLs.isEmpty,
              !task.cancelled,
              !task.failed else {
            cleanupTempInboxFilesIfNeeded([inboxURL])
            return true
        }

        prepareTimeoutTask?.cancel()
        prepareTimeoutTask = nil

        let fm = FileManager.default
        let primaryDest = destURLs[0]
        do {
            if fm.fileExists(atPath: primaryDest.path) {
                _ = try fm.replaceItemAt(primaryDest, withItemAt: inboxURL)
            } else {
                try fm.moveItem(at: inboxURL, to: primaryDest)
            }
            cleanupTempInboxFilesIfNeeded([inboxURL])
        } catch {
            do {
                if fm.fileExists(atPath: primaryDest.path) {
                    try fm.removeItem(at: primaryDest)
                }
                try fm.copyItem(at: inboxURL, to: primaryDest)
                cleanupTempInboxFilesIfNeeded([inboxURL])
            } catch let copyErr {
                cleanupTempInboxFilesIfNeeded([inboxURL])
                for dest in destURLs {
                    Self.removeZeroBytePlaceholderIfUnchanged(at: dest)
                }
                task.failed = true
                activePasteTask = task
                ClipboardFileProgressWindowController.shared.showFailure(
                    taskID: task.taskID,
                    reason: copyErr.localizedDescription
                )
                onEmitPasteProgressMirror?(task.offerID, ClipboardFileProgressMirrorPayload(
                    phase: "failed",
                    task_id: task.taskID,
                    offer_id: task.offerID,
                    dest_folder: task.destinationFolderName,
                    blob_id: nil,
                    name: nil,
                    received: nil,
                    total: nil,
                    error_code: "generic",
                    error_detail: ""
                ))
                return true
            }
        }

        // If the user pasted the same offer into additional folders while downloading, copy there too.
        for extraDest in destURLs.dropFirst() {
            do {
                if fm.fileExists(atPath: extraDest.path) {
                    try fm.removeItem(at: extraDest)
                }
                try fm.copyItem(at: primaryDest, to: extraDest)
            } catch {
                Self.removeZeroBytePlaceholderIfUnchanged(at: extraDest)
            }
        }

        recordFileEcho([primaryDest], includeContent: Self.isImageFile(primaryDest))
        var echoHashes = [String]()
        if !task.offerHash.isEmpty {
            echoHashes.append(task.offerHash)
        }
        recordReceived(echoHashes)

        task.completedBlobIDs.insert(blobID)
        activePasteTask = task
        ClipboardFileProgressWindowController.shared.markBlobCompleted(blobID: blobID)
        onEmitPasteProgressMirror?(task.offerID, ClipboardFileProgressMirrorPayload(
            phase: "blob_done",
            task_id: task.taskID,
            offer_id: task.offerID,
            dest_folder: nil,
            blob_id: blobID,
            name: nil,
            received: nil,
            total: nil,
            error_code: nil,
            error_detail: nil
        ))
        if task.allCompleted {
            ClipboardFileProgressWindowController.shared.finishAndClose(taskID: task.taskID)
            onEmitPasteProgressMirror?(task.offerID, ClipboardFileProgressMirrorPayload(
                phase: "closed",
                task_id: task.taskID,
                offer_id: task.offerID,
                dest_folder: nil,
                blob_id: nil,
                name: nil,
                received: nil,
                total: nil,
                error_code: nil,
                error_detail: nil
            ))
            activePasteTask = nil
        }
        return true
    }

    private static func removeZeroBytePlaceholderIfUnchanged(at url: URL) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              size == 0 else {
            return
        }
        try? fm.removeItem(at: url)
    }

    func resetPeerState(_ peer: OpenUUBridge) {
        stateGeneration += 1
        peerStates[ObjectIdentifier(peer)] = PeerClipboardState(connectedAtGeneration: stateGeneration)
    }

    private func peerCurrentlyHolds(_ peer: OpenUUBridge, dataHash: String, imagePixelHash: String? = nil) -> Bool {
        let key = ObjectIdentifier(peer)
        let state = peerStates[key] ?? PeerClipboardState()
        let effectiveHash: String?
        let effectivePxHash: String?
        if lastBroadcastGeneration > state.connectedAtGeneration &&
            lastBroadcastGeneration >= state.directUpdatedGeneration {
            effectiveHash = lastBroadcastHash
            effectivePxHash = lastBroadcastImagePixelHash
        } else if state.directUpdatedGeneration > state.connectedAtGeneration {
            effectiveHash = state.directHash
            effectivePxHash = state.directImagePixelHash
        } else {
            return false
        }
        if !dataHash.isEmpty && dataHash == effectiveHash {
            return true
        }
        if let px = imagePixelHash, !px.isEmpty, px == effectivePxHash {
            return true
        }
        return false
    }

    private func recordPeerHolds(_ peer: OpenUUBridge, dataHash: String?, imagePixelHash: String?) {
        let key = ObjectIdentifier(peer)
        var state = peerStates[key] ?? PeerClipboardState()
        stateGeneration += 1
        state.directUpdatedGeneration = stateGeneration
        state.directHash = dataHash
        state.directImagePixelHash = imagePixelHash
        peerStates[key] = state
    }

    private func recordBroadcastHolds(dataHash: String?, imagePixelHash: String?) {
        stateGeneration += 1
        lastBroadcastGeneration = stateGeneration
        lastBroadcastHash = dataHash
        lastBroadcastImagePixelHash = imagePixelHash
    }

    /// Call immediately before sending paste shortcut (`⌘V` / `⌃V`) to push fresh or pre-connection local text/image.
    @discardableResult
    func syncNowIfChanged(target: OpenUUBridge? = nil) async -> Bool {
        guard isRunning, isEnabled else { return false }
        return await checkLocalPasteboardIfChanged(pasteTarget: target)
    }

    private func recordFileEcho(_ urls: [URL], includeContent: Bool) {
        Task {
            let hashes = await worker.run { self.buildFileHashes(for: urls, includeContentOnlyForCache: includeContent) }
            recordReceived(hashes)
        }
    }

    /// Call after an internal pasteboard write (e.g., local invite code or dropped file injection) so we don't echo it back.
    func ignoreCurrentPasteboardChange(forFiles urls: [URL] = []) {
        lastObservedChangeCount = pasteboard.changeCount
        if urls.isEmpty {
            ignoredChangeCount = lastObservedChangeCount
        } else {
            recordFileEcho(urls, includeContent: true)
            postApplyCooldownUntil = CFAbsoluteTimeGetCurrent() + 1.0
            lastAppliedWasImage = urls.count == 1 && Self.isImageFile(urls[0])
        }
    }

    func applyRemoteClipboardFiles(_ urls: [URL], isBatchUpdate: Bool = false, sourceBridge: OpenUUBridge? = nil) async {
        guard isEnabled, !urls.isEmpty else { return }
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return }

        let singleImage = existing.count == 1 && Self.isImageFile(existing[0])
        let hashes = await worker.run { self.buildFileHashes(for: existing, includeContentOnlyForCache: singleImage) }
        guard isEnabled else { return }
        if let sourceBridge, let idHash = hashes.first, !idHash.isEmpty {
            recordPeerHolds(sourceBridge, dataHash: idHash, imagePixelHash: nil)
        }

        // Echo guard: suppress only if this item was just sent within the short TTL window.
        if !isBatchUpdate && hasActiveSent(hashes) {
            cleanupTempInboxFilesIfNeeded(existing)
            return
        }
        currentLocalOffer = nil
        activeRemoteOffer = nil
        placeholderWatcher.stopWatchingOnly()
        recordReceived(hashes)

        let pb = pasteboard
        pb.clearContents()
        pb.writeObjects(existing as [NSURL])
        lastObservedChangeCount = pb.changeCount
        postApplyCooldownUntil = CFAbsoluteTimeGetCurrent() + 1.0
        lastAppliedWasImage = singleImage

        let names = existing.map(\.lastPathComponent).joined(separator: ", ")
        onStatusLog?(L10n.f("log.clipboard_synced_files", names))
    }

    func applyRemoteClipboard(
        hash: String,
        clipKind: Int32,
        text: String?,
        mimeType: String?,
        imageBase64: String?,
        sourceBridge: OpenUUBridge? = nil
    ) async {
        guard isEnabled, !hash.isEmpty else { return }
        if hasActiveSent([hash]) {
            if let sourceBridge {
                recordPeerHolds(sourceBridge, dataHash: hash, imagePixelHash: nil)
            }
            return
        }

        let pb = pasteboard
        switch clipKind {
        case 0: // TEXT
            guard let text, !text.isEmpty else { return }
            let localTextHash = await worker.run { self.sha256Hex(prefix: "text:", data: Data(text.utf8)) }
            guard isEnabled else { return }
            if hasActiveSent([hash, localTextHash]) {
                if let sourceBridge {
                    recordPeerHolds(sourceBridge, dataHash: localTextHash, imagePixelHash: nil)
                }
                return
            }
            currentLocalOffer = nil
            activeRemoteOffer = nil
            placeholderWatcher.stopWatchingOnly()
            recordReceived([hash, localTextHash])

            pb.clearContents()
            pb.setString(text, forType: .string)
            lastObservedChangeCount = pb.changeCount
            if let sourceBridge {
                recordPeerHolds(sourceBridge, dataHash: localTextHash, imagePixelHash: nil)
            }
            postApplyCooldownUntil = CFAbsoluteTimeGetCurrent() + 0.8
            lastAppliedWasImage = false
            onStatusLog?(L10n.f("log.clipboard_synced_text", text.count))

        case 1: // IMAGE
            guard let b64 = imageBase64, !b64.isEmpty else { return }
            let decoded = await worker.run { () -> (Data, String, String?, Data?)? in
                guard let data = Data(base64Encoded: b64), !data.isEmpty, data.count <= Self.maxImageBytes else { return nil }
                let tiff = mimeType?.lowercased().hasPrefix("image/jp") == true ? NSImage(data: data)?.tiffRepresentation : nil
                return (data, self.sha256Hex(prefix: "image:", data: data), self.computeCanonicalImagePixelHash(data: data), tiff)
            }
            guard isEnabled, let (data, localImageHash, pxHash, tiff) = decoded else { return }
            var hashes = [hash, localImageHash]
            if let pxHash {
                hashes.append(pxHash)
            }
            if hasActiveSent(hashes) {
                if let sourceBridge {
                    recordPeerHolds(sourceBridge, dataHash: localImageHash, imagePixelHash: pxHash)
                }
                return
            }
            currentLocalOffer = nil
            recordReceived(hashes)

            pb.clearContents()
            let mime = (mimeType ?? "image/png").lowercased()
            if mime == "image/jpeg" || mime == "image/jpg" {
                pb.setData(data, forType: NSPasteboard.PasteboardType("public.jpeg"))
                if let tiff {
                    pb.setData(tiff, forType: .tiff)
                }
            } else {
                pb.setData(data, forType: .png)
            }
            lastObservedChangeCount = pb.changeCount
            if let sourceBridge {
                recordPeerHolds(sourceBridge, dataHash: localImageHash, imagePixelHash: pxHash)
            }
            postApplyCooldownUntil = CFAbsoluteTimeGetCurrent() + 1.0
            lastAppliedWasImage = true
            let kb = max(1, data.count / 1024)
            onStatusLog?(L10n.f("log.clipboard_synced_image", kb))

        default:
            break
        }
    }

    @discardableResult
    private func checkLocalPasteboardIfChanged(pasteTarget: OpenUUBridge? = nil) async -> Bool {
        guard isRunning, isEnabled else { return false }
        let pb = pasteboard
        let currentCount = pb.changeCount
        if currentCount == ignoredChangeCount {
            return false
        }
        let countChanged = currentCount != lastObservedChangeCount
        if !countChanged && pasteTarget == nil {
            return false
        }

        let rawTypes = Set((pb.types ?? []).map(\.rawValue))
        // Never sync concealed/transient items from password managers (1Password, Keychain, etc.).
        if !rawTypes.isDisjoint(with: Self.concealedTypes) {
            if countChanged {
                lastObservedChangeCount = currentCount
            }
            return false
        }

        let inPostApplyWindow = CFAbsoluteTimeGetCurrent() < postApplyCooldownUntil

        // Handle file URLs on pasteboard (Finder file copy OR clipboard-history manager materialized image file).
        if rawTypes.contains(NSPasteboard.PasteboardType.fileURL.rawValue) {
            if countChanged {
                lastObservedChangeCount = currentCount
                cachedFileHashes = nil
            }
            let regularFiles: [URL]
            let isClipboardCacheImage: Bool
            var candidateHashes: [String]
            let idHash: String

            let fm = FileManager.default
            if !countChanged,
               let cached = cachedFileHashes,
               cached.changeCount == currentCount,
               Self.cachedFileStatsStillMatch(cached.fileStats, fileManager: fm) {
                regularFiles = cached.urls
                isClipboardCacheImage = cached.isClipboardCacheImage
                candidateHashes = cached.candidateHashes
                idHash = cached.idHash
            } else {
                guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
                    return false
                }
                let maxFileBytes: Int64 = 512 * 1024 * 1024
                var stats: [(url: URL, size: UInt64, mtime: TimeInterval)] = []
                regularFiles = urls.compactMap { rawURL -> URL? in
                    let url = rawURL.standardizedFileURL
                    if url.path.contains("/openuu-clip-placeholders/") {
                        return nil
                    }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
                    let attrs = try? fm.attributesOfItem(atPath: url.path)
                    let size = (attrs?[.size] as? Int64) ?? 0
                    guard size >= 0 && size <= maxFileBytes else { return nil }
                    let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    stats.append((url: url, size: UInt64(size), mtime: mtime))
                    return url
                }
                guard !regularFiles.isEmpty else { return false }

                let isSingleImageFile = regularFiles.count == 1 && Self.isImageFile(regularFiles[0])
                let isFinderFileCopy = rawTypes.contains("com.apple.finder.noderef")
                isClipboardCacheImage = isSingleImageFile && !isFinderFileCopy && Self.looksLikeClipboardManagerCacheFile(regularFiles[0])

                candidateHashes = await worker.run { self.buildFileHashes(for: regularFiles, includeContentOnlyForCache: isSingleImageFile) }
                guard isEnabled, isRunning, pb.changeCount == currentCount else { return false }
                idHash = candidateHashes.first ?? ""
                cachedFileHashes = (
                    changeCount: currentCount,
                    urls: regularFiles,
                    fileStats: stats,
                    idHash: idHash,
                    candidateHashes: candidateHashes,
                    isClipboardCacheImage: isClipboardCacheImage
                )
            }

            // Pre-paste resend path when pasteboard has not changed since connect/last poll:
            // if the target peer does not currently hold this file offer, send it directly to `pasteTarget`.
            if !countChanged {
                guard let pasteTarget, !idHash.isEmpty, !peerCurrentlyHolds(pasteTarget, dataHash: idHash) else {
                    return false
                }
                if isClipboardCacheImage,
                   let imagePayload = await extractImageFromPasteboard(pb, fallback: regularFiles[0]) {
                    return await emitImageIfNeeded(changeCount: currentCount,
                        mimeType: imagePayload.mimeType,
                        data: imagePayload.data,
                        countChanged: false,
                        inPostApplyWindow: inPostApplyWindow,
                        pasteTarget: pasteTarget
                    )
                }
                let offer = reusableOrNewLocalOffer(for: regularFiles, idHash: idHash)
                recordSent(candidateHashes)
                recordPeerHolds(pasteTarget, dataHash: idHash, imagePixelHash: nil)
                if pasteTarget.peerSupportsLazyClipboardFiles {
                    let metaJSON = (try? String(data: JSONEncoder().encode(offer.items), encoding: .utf8)) ?? "[]"
                    pasteTarget.sendClipboardFilesMeta(
                        hash: idHash,
                        blobID: offer.offerID,
                        mimeType: Self.fileOfferMimeType,
                        metaJSON: metaJSON
                    )
                } else {
                    for url in regularFiles {
                        pasteTarget.sendFileBlob(windowID: 0, x: 0, y: 0, fileURL: url)
                    }
                }
                return true
            }

            // Suppress if this pasteboard change is an echo of a recently applied remote item.
            if isEchoOfRecentReceive(candidateHashes) {
                return false
            }

            if inPostApplyWindow && lastAppliedWasImage && isClipboardCacheImage {
                recordReceived(candidateHashes)
                return false
            }

            if isClipboardCacheImage,
               let imagePayload = await extractImageFromPasteboard(pb, fallback: regularFiles[0]) {
                let (imgDataHash, px) = await imageHashes(imagePayload.data)
                guard pb.changeCount == currentCount, isRunning, isEnabled else { return false }
                candidateHashes.append(imgDataHash)
                if let px {
                    candidateHashes.append(px)
                }
                if isEchoOfRecentReceive(candidateHashes) {
                    return false
                }
                recordSent(candidateHashes)
                recordBroadcastHolds(dataHash: imgDataHash, imagePixelHash: px)
                onSendImage?(imgDataHash, imagePayload.mimeType, imagePayload.data)
                return false
            }

            recordSent(candidateHashes)
            activeRemoteOffer = nil
            placeholderWatcher.stopWatchingOnly()
            if let onSendFileOffer {
                let offer = reusableOrNewLocalOffer(for: regularFiles, idHash: idHash)
                let effectiveHash = idHash.isEmpty ? offer.offerID : idHash
                recordBroadcastHolds(dataHash: effectiveHash, imagePixelHash: nil)
                onSendFileOffer(effectiveHash, offer.offerID, offer.items, regularFiles)
            } else {
                currentLocalOffer = nil
                if !idHash.isEmpty {
                    recordBroadcastHolds(dataHash: idHash, imagePixelHash: nil)
                }
                onSendFiles?(regularFiles)
                return true
            }
            return true
        }

        lastObservedChangeCount = currentCount

        // Priority 1: Image on pasteboard (screenshots, browser or chat "Copy Image").
        if let imagePayload = await extractImageFromPasteboard(pb) {
            guard pb.changeCount == currentCount, isRunning, isEnabled else { return false }
            if countChanged {
                currentLocalOffer = nil
                activeRemoteOffer = nil
                placeholderWatcher.stopWatchingOnly()
            }
            return await emitImageIfNeeded(changeCount: currentCount,
                mimeType: imagePayload.mimeType,
                data: imagePayload.data,
                countChanged: countChanged,
                inPostApplyWindow: inPostApplyWindow,
                pasteTarget: pasteTarget
            )
        }

        guard pb.changeCount == currentCount else { return false }
        // Priority 2: Plain UTF-8 text.
        if let text = pb.string(forType: .string), !text.isEmpty {
            if countChanged {
                currentLocalOffer = nil
                activeRemoteOffer = nil
                placeholderWatcher.stopWatchingOnly()
            }
            let utf8 = Data(text.utf8)
            guard utf8.count <= Self.maxTextBytes else { return false }
            let hash = await worker.run { self.sha256Hex(prefix: "text:", data: utf8) }
            guard isRunning, isEnabled, pb.changeCount == currentCount else { return false }
            if countChanged && !isEchoOfRecentReceive([hash]) {
                recordSent([hash])
                recordBroadcastHolds(dataHash: hash, imagePixelHash: nil)
                onSendText?(hash, text)
                return true
            }
            if let pasteTarget, !peerCurrentlyHolds(pasteTarget, dataHash: hash) {
                recordSent([hash])
                recordPeerHolds(pasteTarget, dataHash: hash, imagePixelHash: nil)
                pasteTarget.sendClipboardText(hash: hash, text: text)
                return true
            }
        }
        return false
    }

    private static func cachedFileStatsStillMatch(
        _ stats: [(url: URL, size: UInt64, mtime: TimeInterval)],
        fileManager fm: FileManager
    ) -> Bool {
        for item in stats {
            guard let attrs = try? fm.attributesOfItem(atPath: item.url.path) else {
                return false
            }
            let size = (attrs[.size] as? UInt64) ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            if size != item.size || abs(mtime - item.mtime) > 1.0 {
                return false
            }
        }
        return true
    }

    private func reusableOrNewLocalOffer(
        for regularFiles: [URL],
        idHash: String
    ) -> (offerID: String, hash: String, items: [ClipboardFileOfferItem], entries: [LocalClipboardFileEntry]) {
        let fm = FileManager.default
        if let existing = currentLocalOffer,
           !idHash.isEmpty,
           existing.hash == idHash,
           existing.entries.count == regularFiles.count {
            let allUnchanged = existing.entries.allSatisfy { entry in
                guard let attrs = try? fm.attributesOfItem(atPath: entry.url.path) else { return false }
                let sz = (attrs[.size] as? UInt64) ?? 0
                let mt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return sz == entry.expectedSize && abs(mt - entry.expectedMtime) <= 1.0
            }
            if allUnchanged {
                return existing
            }
        }

        let offerID = UUID().uuidString
        var offerItems: [ClipboardFileOfferItem] = []
        var localEntries: [LocalClipboardFileEntry] = []
        for url in regularFiles {
            let bid = UUID().uuidString
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let sz = (attrs?[.size] as? UInt64) ?? 0
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            offerItems.append(ClipboardFileOfferItem(blob_id: bid, name: url.lastPathComponent, size: sz))
            localEntries.append(LocalClipboardFileEntry(blobID: bid, url: url, expectedSize: sz, expectedMtime: mtime))
        }
        let created = (offerID: offerID, hash: idHash, items: offerItems, entries: localEntries)
        currentLocalOffer = created
        return created
    }

    private func emitImageIfNeeded(
        changeCount: Int,
        mimeType: String,
        data: Data,
        countChanged: Bool,
        inPostApplyWindow: Bool,
        pasteTarget: OpenUUBridge?
    ) async -> Bool {
        guard !data.isEmpty, data.count <= Self.maxImageBytes else { return false }
        let (dataHash, pxHash) = await imageHashes(data)
        guard isRunning, isEnabled, pasteboard.changeCount == changeCount else { return false }
        var hashes = [dataHash]
        if let pxHash {
            hashes.append(pxHash)
        }
        if countChanged && !isEchoOfRecentReceive(hashes) && !(inPostApplyWindow && lastAppliedWasImage) {
            recordSent(hashes)
            recordBroadcastHolds(dataHash: dataHash, imagePixelHash: pxHash)
            onSendImage?(dataHash, mimeType, data)
            return true
        }
        if let pasteTarget, !peerCurrentlyHolds(pasteTarget, dataHash: dataHash, imagePixelHash: pxHash) {
            recordSent(hashes)
            recordPeerHolds(pasteTarget, dataHash: dataHash, imagePixelHash: pxHash)
            pasteTarget.sendClipboardImage(hash: dataHash, mimeType: mimeType, data: data)
            return true
        }
        return false
    }

    // MARK: - TTL Echo Guard & Fingerprinting

    private func pruneExpired(_ table: inout [String: CFAbsoluteTime], now: CFAbsoluteTime) {
        if table.isEmpty { return }
        table = table.filter { $0.value > now }
    }

    private func hasActiveSent(_ hashes: [String]) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        pruneExpired(&recentSentHashes, now: now)
        return hashes.contains { !$0.isEmpty && (recentSentHashes[$0] ?? 0) > now }
    }

    private func isEchoOfRecentReceive(_ hashes: [String]) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        pruneExpired(&recentReceivedHashes, now: now)
        for h in hashes where !h.isEmpty {
            if (recentReceivedHashes[h] ?? 0) > now || lastAppliedHashes.contains(h) {
                return true
            }
        }
        return false
    }

    private func recordReceived(_ hashes: [String]) {
        let now = CFAbsoluteTimeGetCurrent()
        pruneExpired(&recentReceivedHashes, now: now)
        let expiry = now + Self.echoGuardTTL
        lastAppliedHashes.removeAll()
        for h in hashes where !h.isEmpty {
            recentReceivedHashes[h] = expiry
            lastAppliedHashes.insert(h)
        }
    }

    private func recordSent(_ hashes: [String]) {
        let now = CFAbsoluteTimeGetCurrent()
        pruneExpired(&recentSentHashes, now: now)
        let expiry = now + Self.echoGuardTTL
        // User actively copied new local content: clear the previous remote-applied echo marker
        // so re-copying an earlier file later will never be mistaken for an echo.
        lastAppliedHashes.removeAll()
        for h in hashes where !h.isEmpty {
            recentSentHashes[h] = expiry
        }
    }

    nonisolated private func buildFileHashes(for urls: [URL], includeContentOnlyForCache: Bool) -> [String] {
        var hashes = [computeFileListIdentityHash(urls)]
        if includeContentOnlyForCache {
            hashes.append(computeFileListContentHash(urls))
            if urls.count == 1, Self.isImageFile(urls[0]) {
                if let pxHash = computeCanonicalImagePixelHash(fileURL: urls[0]) {
                    hashes.append(pxHash)
                }
                if let rawData = try? Data(contentsOf: urls[0]), !rawData.isEmpty, rawData.count <= Self.maxImageBytes {
                    hashes.append(sha256Hex(prefix: "image:", data: rawData))
                }
            }
        }
        return hashes
    }

    nonisolated private static func isImageFile(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    private static func looksLikeClipboardManagerCacheFile(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/clipbara") || path.contains("/maccy") || path.contains("/ecopaste") ||
           path.contains("/paste/") || path.contains("/cleanclip") || path.contains("/utools") ||
           path.contains("/raycast") || path.contains("/openuu-inbox/") {
            return true
        }
        let name = url.deletingPathExtension().lastPathComponent
        if name.hasPrefix("mac_"), name.dropFirst(4).allSatisfy(\.isNumber), name.count >= 14 {
            return true
        }
        return false
    }

    private func cleanupTempInboxFilesIfNeeded(_ urls: [URL]) {
        let fm = FileManager.default
        for url in urls where url.path.contains("/openuu-inbox/") {
            try? fm.removeItem(at: url.deletingLastPathComponent())
        }
    }

    /// Computes a deterministic pixel hash (`64×64` 5-bit sRGB RGBA + original pixel dimensions) so the exact same
    /// image re-encoded across PNG, TIFF, Windows GDI+ Bitmap, JPEG, or `mac_<ms>.png` files always matches!
    nonisolated private func computeCanonicalImagePixelHash(data: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return computeCanonicalImagePixelHash(cgImage: cgImage)
    }

    nonisolated private func computeCanonicalImagePixelHash(fileURL: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return computeCanonicalImagePixelHash(cgImage: cgImage)
    }

    nonisolated private func computeCanonicalImagePixelHash(cgImage: CGImage) -> String? {
        let origW = cgImage.width
        let origH = cgImage.height
        guard origW > 0, origH > 0 else { return nil }

        let side = 64
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: side * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = pixels.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return nil }

        // Mask top 5 bits (`0xF8`) per channel so ±7/255 ColorSync / GDI+ / JPEG rounding produces identical digests.
        for i in pixels.indices {
            pixels[i] &= 0xF8
        }

        var hasher = SHA256()
        hasher.update(data: Data("img-px:\(origW)x\(origH):".utf8))
        hasher.update(data: Data(pixels))
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes filename and sampled file content so renamed or edited files produce distinct digests.
    nonisolated private func computeFileListIdentityHash(_ urls: [URL]) -> String {
        let perFile = urls.map { url -> String in
            let name = url.lastPathComponent
            let content = computeSingleFileContentHash(url)
            return "\(name)#\(content)"
        }.sorted().joined(separator: "|")
        return sha256Hex(prefix: "files-id:", data: Data(perFile.utf8))
    }

    /// Hashes actual file byte content (head 1 MiB + tail 1 MiB + byte length) instead of filename,
    /// defeating timestamped filenames (`mac_1795496970172.png` -> `mac_1795496973909.png`).
    nonisolated private func computeFileListContentHash(_ urls: [URL]) -> String {
        let perFile = urls.map { computeSingleFileContentHash($0) }.sorted().joined(separator: "|")
        return sha256Hex(prefix: "files-content:", data: Data(perFile.utf8))
    }

    nonisolated private func computeSingleFileContentHash(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? UInt64) ?? 0
        if size == 0 {
            return "empty:0"
        }
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return "\(url.lastPathComponent):\(size)"
        }
        defer { try? fh.close() }

        let sampleChunk = 1024 * 1024 // 1 MiB
        var hasher = SHA256()
        hasher.update(data: Data("sz=\(size):".utf8))
        if let head = try? fh.read(upToCount: sampleChunk) {
            hasher.update(data: head)
        }
        if size > UInt64(sampleChunk) {
            if size > UInt64(sampleChunk * 2) {
                let midOffset = size / 2
                let midLen = min(64 * 1024, Int(size - midOffset))
                if (try? fh.seek(toOffset: midOffset)) != nil,
                   let mid = try? fh.read(upToCount: midLen) {
                    hasher.update(data: mid)
                }
            }
            let tailOffset = size > UInt64(sampleChunk * 2) ? (size - UInt64(sampleChunk)) : UInt64(sampleChunk)
            if (try? fh.seek(toOffset: tailOffset)) != nil,
               let tail = try? fh.read(upToCount: sampleChunk) {
                hasher.update(data: tail)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Image Extraction & Compression

    private func imageHashes(_ data: Data) async -> (String, String?) {
        await worker.run {
            (self.sha256Hex(prefix: "image:", data: data), self.computeCanonicalImagePixelHash(data: data))
        }
    }

    private func extractImageFromPasteboard(_ pb: NSPasteboard, fallback: URL? = nil) async -> (mimeType: String, data: Data)? {
        if let png = pb.data(forType: .png), !png.isEmpty {
            return await worker.run { self.compressIfNeeded(pngData: png) }
        }
        if let jpg = pb.data(forType: NSPasteboard.PasteboardType("public.jpeg")), !jpg.isEmpty, jpg.count <= Self.maxImageBytes {
            return ("image/jpeg", jpg)
        }
        let tiff = pb.data(forType: .tiff)
        return await worker.run {
            if let tiff, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                return self.compressIfNeeded(pngData: png, existingRep: rep)
            }
            return fallback.flatMap { self.loadImageFileIfSupported($0) }
        }
    }

    nonisolated private func compressIfNeeded(pngData: Data, existingRep: NSBitmapImageRep? = nil) -> (mimeType: String, data: Data)? {
        if pngData.count <= Self.pngToJpegThreshold {
            return ("image/png", pngData)
        }
        if let rep = existingRep ?? NSBitmapImageRep(data: pngData),
           let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88]),
           jpg.count <= Self.maxImageBytes {
            return ("image/jpeg", jpg)
        }
        return pngData.count <= Self.maxImageBytes ? ("image/png", pngData) : nil
    }

    nonisolated private func loadImageFileIfSupported(_ url: URL) -> (mimeType: String, data: Data)? {
        let ext = url.pathExtension.lowercased()
        guard Self.imageExtensions.contains(ext) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size > 0, size <= Self.maxImageBytes else {
            return nil
        }
        if ext == "png", let data = try? Data(contentsOf: url) {
            return compressIfNeeded(pngData: data)
        }
        if (ext == "jpg" || ext == "jpeg"), let data = try? Data(contentsOf: url) {
            return ("image/jpeg", data)
        }
        if let img = NSImage(contentsOf: url),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return compressIfNeeded(pngData: png, existingRep: rep)
        }
        return nil
    }

    nonisolated private func sha256Hex(prefix: String, data: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(prefix.utf8))
        hasher.update(data: data)
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
