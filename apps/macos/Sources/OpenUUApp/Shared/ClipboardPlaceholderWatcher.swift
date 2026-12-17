import CoreServices
import Darwin
import Foundation

struct ClipboardPlaceholderMeta: Codable, Sendable {
    let offer_id: String
    let blob_id: String
    let name: String
    let size: UInt64
}

/// Creates lightweight xattr-tagged placeholder files for remote clipboard offers and uses
/// FSEvents to detect the exact destination directory where Finder pastes them.
final class ClipboardPlaceholderWatcher: @unchecked Sendable {
    static let xattrName = "ren.onekb.openuu.clip-placeholder"

    private let queue = DispatchQueue(label: "ren.onekb.openuu.clip.fsevents", qos: .utility)
    private let stateLock = NSLock()
    private var streamRef: FSEventStreamRef?
    private var activeOfferID: String?
    private var activeOfferFilenames: Set<String> = []
    private let placeholderRootPath: String
    private let userLibraryPrefix: String
    private let iCloudDrivePrefix: String
    private let cloudStoragePrefix: String

    /// Called on the main queue when a pasted placeholder file with our xattr is detected.
    var onPlaceholderPasted: ((_ meta: ClipboardPlaceholderMeta, _ destinationURL: URL) -> Void)?
    /// Called on the main queue when `getxattr` fails with EPERM/EACCES on a candidate destination file.
    var onPermissionDenied: ((_ filename: String, _ folderName: String) -> Void)?

    init() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openuu-clip-placeholders", isDirectory: true)
            .standardizedFileURL
        self.placeholderRootPath = root.path
        let libraryDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library")
        self.userLibraryPrefix = libraryDir + "/"
        self.iCloudDrivePrefix = (libraryDir as NSString).appendingPathComponent("Mobile Documents") + "/"
        self.cloudStoragePrefix = (libraryDir as NSString).appendingPathComponent("CloudStorage") + "/"
    }

    deinit {
        stopWatching()
    }

    /// Creates zero-byte placeholder files tagged with `xattrName` for `offerID` and starts watching.
    func preparePlaceholders(offerID: String, items: [ClipboardFileOfferItem]) -> [URL] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: placeholderRootPath, isDirectory: true)
        cleanupAllPlaceholderDirs()

        let offerDir = rootURL.appendingPathComponent(offerID, isDirectory: true)
        do {
            try fm.createDirectory(at: offerDir, withIntermediateDirectories: true)
        } catch {
            OpenUULogger.shared.warn("CLIP", "failed to create placeholder dir: \(error.localizedDescription)")
            return []
        }

        var urls: [URL] = []
        var usedNames: Set<String> = []
        for item in items {
            let safeName = sanitizeFilename(item.name, usedNames: &usedNames)
            let fileURL = offerDir.appendingPathComponent(safeName)
            guard fm.createFile(atPath: fileURL.path, contents: Data()) else { continue }

            let meta = ClipboardPlaceholderMeta(
                offer_id: offerID,
                blob_id: item.blob_id,
                name: item.name,
                size: item.size
            )
            if let data = try? JSONEncoder().encode(meta) {
                let rc = data.withUnsafeBytes { rawBuf -> Int32 in
                    guard let ptr = rawBuf.baseAddress else { return -1 }
                    return setxattr(fileURL.path, Self.xattrName, ptr, data.count, 0, 0)
                }
                if rc != 0 {
                    OpenUULogger.shared.warn("CLIP", "setxattr failed path=\(fileURL.path) errno=\(errno)")
                }
            }
            urls.append(fileURL)
        }

        if !urls.isEmpty {
            stateLock.lock()
            activeOfferID = offerID
            activeOfferFilenames = usedNames
            stateLock.unlock()
            startWatchingIfNeeded()
        }
        return urls
    }

    /// Stops FSEvents immediately when the clipboard switches away from our placeholders.
    func stopWatchingOnly() {
        stateLock.lock()
        activeOfferID = nil
        activeOfferFilenames.removeAll()
        stateLock.unlock()
        stopWatching()
    }

    func stopWatchingAndCleanup() {
        stopWatchingOnly()
        cleanupAllPlaceholderDirs()
    }

    private func cleanupAllPlaceholderDirs() {
        let fm = FileManager.default
        if fm.fileExists(atPath: placeholderRootPath) {
            try? fm.removeItem(atPath: placeholderRootPath)
        }
    }

    private func sanitizeFilename(_ raw: String, usedNames: inout Set<String>) -> String {
        let base = (raw as NSString).lastPathComponent
        let clean = (base.isEmpty || base == "." || base == "..") ? "file.bin" : base
        if usedNames.insert(clean).inserted {
            return clean
        }
        let stem = (clean as NSString).deletingPathExtension
        let ext = (clean as NSString).pathExtension
        var idx = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            if usedNames.insert(candidate).inserted {
                return candidate
            }
            idx += 1
        }
    }

    private func startWatchingIfNeeded() {
        stateLock.lock()
        defer { stateLock.unlock() }
        if streamRef != nil { return }

        let fm = FileManager.default
        var watchPaths: [String] = [NSHomeDirectory()]
        for extra in ["/Volumes", "/Users/Shared", "/tmp"] where fm.fileExists(atPath: extra) {
            watchPaths.append(extra)
        }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )
        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
            guard let info = clientCallBackInfo else { return }
            let watcher = Unmanaged<ClipboardPlaceholderWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self)
            for i in 0..<numEvents {
                guard let path = paths[i] as? String else { continue }
                let flag = eventFlags[i]
                watcher.handleFSEvent(path: path, flags: flag)
            }
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            watchPaths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05,
            flags
        ) else {
            return
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            streamRef = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func stopWatching() {
        stateLock.lock()
        let stream = streamRef
        streamRef = nil
        stateLock.unlock()

        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func isIgnoredPath(_ path: String) -> Bool {
        if path.hasPrefix(placeholderRootPath)
            || path.contains("/openuu-inbox/")
            || path.contains("/.Trash/")
            || path.hasPrefix("/private/var/folders/") {
            return true
        }
        if path.hasPrefix(userLibraryPrefix) {
            // Allow iCloud Drive and File Provider cloud drives (Dropbox, OneDrive, Google Drive, etc.).
            if path.hasPrefix(iCloudDrivePrefix) || path.hasPrefix(cloudStoragePrefix) {
                return false
            }
            return true
        }
        return false
    }

    private func handleFSEvent(path: String, flags: FSEventStreamEventFlags) {
        let isFile = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)) != 0
        let isRemoved = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)) != 0
        let relevantMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemXattrMod
                | kFSEventStreamEventFlagItemCloned
                | kFSEventStreamEventFlagItemRenamed
        )
        guard isFile && !isRemoved && (flags & relevantMask) != 0 else { return }
        guard !isIgnoredPath(path) else { return }

        stateLock.lock()
        let expectedOfferID = activeOfferID
        let expectedNames = activeOfferFilenames
        stateLock.unlock()
        guard let expectedOfferID else { return }

        switch Self.readAndStripPlaceholderXattr(atPath: path) {
        case .matched(let meta):
            guard meta.offer_id == expectedOfferID else { return }
            let destURL = URL(fileURLWithPath: path)
            DispatchQueue.main.async { [weak self] in
                self?.onPlaceholderPasted?(meta, destURL)
            }
        case .permissionDenied:
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            if Self.matchesOfferFilename(name, expectedNames: expectedNames) {
                let folder = url.deletingLastPathComponent().lastPathComponent
                OpenUULogger.shared.warn("CLIP", "getxattr EPERM on candidate paste target path=\(path)")
                DispatchQueue.main.async { [weak self] in
                    self?.onPermissionDenied?(name, folder)
                }
            }
        case .none:
            break
        }
    }

    private static func matchesOfferFilename(_ filename: String, expectedNames: Set<String>) -> Bool {
        if expectedNames.contains(filename) { return true }
        let fileExt = (filename as NSString).pathExtension
        let fileStem = (filename as NSString).deletingPathExtension
        for expected in expectedNames {
            let expectedExt = (expected as NSString).pathExtension
            guard fileExt == expectedExt else { continue }
            let expectedStem = (expected as NSString).deletingPathExtension
            guard !expectedStem.isEmpty, fileStem.hasPrefix(expectedStem) else { continue }
            let suffix = String(fileStem.dropFirst(expectedStem.count))
            if isFinderDuplicateSuffix(suffix) {
                return true
            }
        }
        return false
    }

    /// Matches Finder's auto-generated duplicate suffixes: " 2", " copy", " copy 2", " 副本", " 副本 2", " 拷貝", " 拷貝 2".
    private static func isFinderDuplicateSuffix(_ suffix: String) -> Bool {
        guard suffix.hasPrefix(" ") else { return false }
        let rest = suffix.dropFirst()
        if !rest.isEmpty && rest.allSatisfy(\.isNumber) {
            return true
        }
        for keyword in ["copy", "副本", "拷貝"] {
            if rest == keyword {
                return true
            }
            if rest.hasPrefix(keyword + " ") {
                let tail = rest.dropFirst(keyword.count + 1)
                if !tail.isEmpty && tail.allSatisfy(\.isNumber) {
                    return true
                }
            }
        }
        return false
    }

    private enum XattrReadResult {
        case matched(ClipboardPlaceholderMeta)
        case permissionDenied
        case none
    }

    private static func readAndStripPlaceholderXattr(atPath path: String) -> XattrReadResult {
        let size = getxattr(path, xattrName, nil, 0, 0, 0)
        if size < 0 {
            if errno == EPERM || errno == EACCES {
                return .permissionDenied
            }
            return .none
        }
        guard size > 0 && size <= 8192 else { return .none }

        var buf = [UInt8](repeating: 0, count: size)
        let readLen = getxattr(path, xattrName, &buf, size, 0, 0)
        guard readLen == size else { return .none }

        let data = Data(buf)
        guard let meta = try? JSONDecoder().decode(ClipboardPlaceholderMeta.self, from: data) else {
            return .none
        }
        _ = removexattr(path, xattrName, 0)
        return .matched(meta)
    }
}
