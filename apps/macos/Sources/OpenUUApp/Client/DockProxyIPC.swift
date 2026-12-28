import AppKit
import Darwin
import Foundation

/// Minimal input/control sink required by `ProxyWindowController` & `ProxyInteractiveView`.
/// Implemented directly by `OpenUUBridge` (in-process fallback) and `IPCProxyInputSink` (out-of-process Dock proxy).
protocol ProxyInputSink: AnyObject {
    func sendMouse(
        windowID: UInt32,
        x: Float,
        y: Float,
        type: UInt8,
        button: UInt32,
        clickCount: UInt32,
        modifiers: UInt32
    )
    func sendScroll(
        windowID: UInt32,
        x: Float,
        y: Float,
        deltaX: Float,
        deltaY: Float,
        isContinuous: Bool,
        modifiers: UInt32
    )
    func sendKey(
        windowID: UInt32,
        keyCode: UInt32,
        isDown: Bool,
        isRepeat: Bool,
        modifiers: UInt32
    )
    func sendTextCommit(windowID: UInt32, text: String)
    func sendResizeWindow(windowID: UInt32, width: Float, height: Float)
    func sendFileBlob(windowID: UInt32, x: Float, y: Float, fileURL: URL)
    func requestKeyframe(windowID: UInt32)
}

extension ProxyInputSink {
    func sendMouse(
        windowID: UInt32,
        x: Float,
        y: Float,
        type: UInt8,
        button: UInt32 = 0,
        clickCount: UInt32 = 1,
        modifiers: UInt32 = 0
    ) {
        sendMouse(
            windowID: windowID,
            x: x,
            y: y,
            type: type,
            button: button,
            clickCount: clickCount,
            modifiers: modifiers
        )
    }
}

extension OpenUUBridge: ProxyInputSink {}

// MARK: - Wire Protocol Over Local Unix Domain Socket

enum DockProxyFrameKind: UInt8 {
    case video = 1
    case control = 2
}

struct ParentToProxyWindowSpec: Codable, Sendable, Equatable {
    let windowID: UInt32
    let title: String
    let kind: Int32
    let parentWindowID: UInt32
    let relX: Float
    let relY: Float
    let width: Float
    let height: Float
    let isOverlayPreview: Bool
    let suggestedOriginX: Float
    let suggestedOriginY: Float
}

struct HostScreenPowerSnapshot: Codable, Equatable, Sendable {
    var supported: Bool = false
    var allowedByHost: Bool = false
    var physicalLan: Bool = false
    var screenOffActive: Bool = false
    var statusHint: String = ""
}

struct HostLockStateSnapshot: Codable, Equatable, Sendable {
    /// 0=unknown, 1=unlocked, 2=locked, 3=unlocking, 4=failed
    var phase: Int = 0
    var autoUnlockAvailable: Bool = false
    var statusHint: String = ""

    var isLockedOrFailing: Bool {
        phase == 2 || phase == 3 || phase == 4
    }

    enum Presentation: Equatable {
        case hidden, overlay(retry: Bool), notice(dismissible: Bool)
    }

    func presentation(isFullDesktop: Bool, dismissed: Bool) -> Presentation {
        guard isLockedOrFailing else { return .hidden }
        if !isFullDesktop { return .overlay(retry: phase != 3 && autoUnlockAvailable) }
        if phase == 3 { return .notice(dismissible: false) }
        if phase == 4 && !dismissed { return .notice(dismissible: true) }
        return .hidden
    }
}

struct HostDisplayOptionSnapshot: Codable, Equatable, Sendable, Identifiable {
    let windowID: UInt32
    let title: String
    let locationHint: String

    var id: UInt32 { windowID }
}

struct ParentToProxyControl: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case syncInitialState
        case windowTopologyItem
        case closeWindow
        case focusWindows
        case cursorUpdate
        case setDebugHUD
        case setAudioMuted
        case setQualityMode
        case setMouseMode
        case setWanJitterMode
        case setRemoteHostOS
        case setHostScreenPower
        case setHostLockState
        case setHostDisplays
        case setLinkMode
        case setLanguage
        case updateBadge
        case updateIcon
        case dragOutStarted
        case dragOutProgress
        case dragOutCompleted
        case dragOutFailed
        case yieldActivation
        case terminate
    }

    let kind: Kind
    var windowSpec: ParentToProxyWindowSpec? = nil
    var windowID: UInt32? = nil
    var targetPID: Int32? = nil
    var cursorKind: String? = nil
    var boolValue: Bool? = nil
    var uint32Value: UInt32? = nil
    var stringValue: String? = nil
    var secondBoolValue: Bool? = nil
    var thirdBoolValue: Bool? = nil
    var blobID: String? = nil
    var filename: String? = nil
    var filePath: String? = nil
    var receivedBytes: UInt64? = nil
    var totalBytes: UInt64? = nil
    var hostScreenPower: HostScreenPowerSnapshot? = nil
    var hostLockState: HostLockStateSnapshot? = nil
    var hostDisplays: [HostDisplayOptionSnapshot]? = nil
    var selectedDisplayWindowID: UInt32? = nil
    var linkTransport: String? = nil
    var mouseMode: UInt32? = nil
}

struct ProxyToParentControl: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case hello
        case mouse
        case scroll
        case key
        case textCommit
        case resizeWindow
        case fileDrop
        case beforePasteShortcut
        case toggleAudioMute
        case setQualityMode
        case setMouseMode
        case setHostScreenOff
        case requestHostUnlock
        case openFullDesktop
        case selectHostDisplay
        case requestKeyframe
        case windowFocusState
        case windowClosedByUser
        case cancelIncomingBlob
        case reopenRequested
        case openMainPanel
        case firstWindowShown
        case videoTelemetry
        case debugLog
        case willTerminate
    }

    let kind: Kind
    var appKey: String? = nil
    var generation: UInt64? = nil
    var pid: Int32? = nil
    var windowID: UInt32? = nil
    var x: Float? = nil
    var y: Float? = nil
    var width: Float? = nil
    var height: Float? = nil
    var mouseType: UInt8? = nil
    var button: UInt32? = nil
    var clickCount: UInt32? = nil
    var modifiers: UInt32? = nil
    var deltaX: Float? = nil
    var deltaY: Float? = nil
    var isContinuous: Bool? = nil
    var keyCode: UInt32? = nil
    var isDown: Bool? = nil
    var isRepeat: Bool? = nil
    var text: String? = nil
    var filePaths: [String]? = nil
    var blobID: String? = nil
    var qualityMode: UInt32? = nil
    var mouseMode: UInt32? = nil
    var boolValue: Bool? = nil
    var secondBoolValue: Bool? = nil
    var windowClosed: Bool? = nil
    var telemetry: VideoStreamTelemetry? = nil
}

enum DockProxyWireCodec {
    private static let videoHeaderSize = 18

    static func encodeFrame(kind: DockProxyFrameKind, payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(kind.rawValue)
        var lenLE = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func encodeControl<T: Encodable>(_ msg: T) -> Data? {
        guard let payload = try? JSONEncoder().encode(msg) else { return nil }
        return encodeFrame(kind: .control, payload: payload)
    }

    static func encodeVideo(_ packet: EncodedVideoPacket) -> Data {
        let payloadLen = videoHeaderSize + packet.data.count
        var out = Data(capacity: 5 + payloadLen)
        out.append(DockProxyFrameKind.video.rawValue)
        var lenLE = UInt32(payloadLen).littleEndian
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }

        out.append(packet.codec)
        out.append(packet.flags)
        var wLE = packet.width.littleEndian
        var hLE = packet.height.littleEndian
        var winLE = packet.windowID.littleEndian
        var tsLE = packet.timestampUS.littleEndian
        withUnsafeBytes(of: &wLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &hLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &winLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &tsLE) { out.append(contentsOf: $0) }
        out.append(packet.data)
        return out
    }

    static func decodeVideo(_ payload: Data) -> EncodedVideoPacket? {
        guard payload.count >= videoHeaderSize else { return nil }
        return payload.withUnsafeBytes { raw -> EncodedVideoPacket? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let codec = base[0]
            let flags = base[1]
            var wLE: UInt16 = 0
            var hLE: UInt16 = 0
            var winLE: UInt32 = 0
            var tsLE: UInt64 = 0
            memcpy(&wLE, base.advanced(by: 2), 2)
            memcpy(&hLE, base.advanced(by: 4), 2)
            memcpy(&winLE, base.advanced(by: 6), 4)
            memcpy(&tsLE, base.advanced(by: 10), 8)
            let annexB = payload.subdata(in: videoHeaderSize..<payload.count)
            return EncodedVideoPacket(
                codec: codec,
                flags: flags,
                windowID: UInt32(littleEndian: winLE),
                timestampUS: UInt64(littleEndian: tsLE),
                width: UInt16(littleEndian: wLE),
                height: UInt16(littleEndian: hLE),
                data: annexB
            )
        }
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        guard fd >= 0, !data.isEmpty else { return fd >= 0 }
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let n = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = Darwin.poll(&pfd, 1, 50)
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func readExact(fd: Int32, count: Int) -> Data? {
        guard fd >= 0, count >= 0 else { return nil }
        if count == 0 { return Data() }
        var buf = Data(count: count)
        let ok = buf.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    return false
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? buf : nil
    }

    static func disableSigPipe(fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 2 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
        var rcvBuf: Int32 = 2 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
    }
}

// MARK: - Parent IPC Server (`OpenUU` Main Process)

final class DockProxyIPCServer: @unchecked Sendable {
    private final class ChildChannel: @unchecked Sendable {
        let fd: Int32
        let generation: UInt64
        let pid: Int32
        let writeQueue: DispatchQueue
        private let stateLock = NSLock()
        private var closed = false

        init(appKey: String, fd: Int32, generation: UInt64, pid: Int32) {
            self.fd = fd
            self.generation = generation
            self.pid = pid
            self.writeQueue = DispatchQueue(
                label: "ren.onekb.openuu.proxyipc.write.\(generation)",
                qos: .userInteractive
            )
        }

        func send(_ frameData: Data) {
            stateLock.lock()
            let isClosed = closed
            stateLock.unlock()
            guard !isClosed else { return }
            writeQueue.async { [weak self] in
                guard let self else { return }
                if !DockProxyWireCodec.writeAll(fd: self.fd, data: frameData) {
                    self.close()
                }
            }
        }

        func close() {
            stateLock.lock()
            if closed {
                stateLock.unlock()
                return
            }
            closed = true
            stateLock.unlock()
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private struct PendingBuffer {
        var controlFrames: [Data] = []
        /// Per-window buffered encoded video frames while the child `.app` wrapper finishes launching (~15–30ms).
        /// Resets cleanly whenever a fresh IDR keyframe arrives so the child always starts from a clean keyframe.
        var videoFramesByWindow: [UInt32: [Data]] = [:]
    }

    let socketPath: String
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var channelsByAppKey: [String: ChildChannel] = [:]
    private var pendingByAppKey: [String: PendingBuffer] = [:]
    /// Keyed by `"\(sessionID)::\(windowID)"` so multiple simultaneous remote hosts never collide on `windowID`.
    private var routeBySessionWindow: [String: String] = [:]
    private var seenVideoWindows: Set<String> = []

    var onChildConnected: (@Sendable (_ appKey: String, _ pid: Int32) -> Void)?
    var onControlMessage: (@Sendable (_ appKey: String, _ msg: ProxyToParentControl) -> Void)?

    init() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let baseTmp = NSTemporaryDirectory()
        let candidate = (baseTmp as NSString).appendingPathComponent("ouu-\(pid).sock")
        // Ensure path always fits inside `sockaddr_un.sun_path` (104 bytes on macOS).
        if candidate.utf8.count < 100 {
            self.socketPath = candidate
        } else {
            self.socketPath = "/tmp/ouu-\(getuid())-\(pid).sock"
        }
        startListening()
    }

    deinit {
        stop()
    }

    private func startListening() {
        unlink(socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        DockProxyWireCodec.disableSigPipe(fd: fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard utf8.count <= maxLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            for (idx, b) in utf8.enumerated() {
                raw[idx] = b
            }
            raw[utf8.count] = 0
        }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            Darwin.close(fd)
            return
        }
        _ = chmod(socketPath, S_IRUSR | S_IWUSR)
        guard Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            return
        }
        self.listenFD = fd

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        lock.lock()
        let lfd = listenFD
        listenFD = -1
        let channels = Array(channelsByAppKey.values)
        channelsByAppKey.removeAll()
        pendingByAppKey.removeAll()
        routeBySessionWindow.removeAll()
        seenVideoWindows.removeAll()
        lock.unlock()

        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        for ch in channels {
            ch.close()
        }
        unlink(socketPath)
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(listenFD, saPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            DockProxyWireCodec.disableSigPipe(fd: clientFD)
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.readClientLoop(fd: clientFD)
            }
        }
    }

    private func readClientLoop(fd: Int32) {
        var boundAppKey: String?
        var boundGeneration: UInt64 = 0

        defer {
            if let key = boundAppKey {
                lock.lock()
                if let cur = channelsByAppKey[key], cur.generation == boundGeneration {
                    channelsByAppKey.removeValue(forKey: key)
                }
                lock.unlock()
            }
            Darwin.close(fd)
        }

        while true {
            guard let header = DockProxyWireCodec.readExact(fd: fd, count: 5) else { break }
            let kindRaw = header[0]
            var lenLE: UInt32 = 0
            _ = header.withUnsafeBytes { raw in
                memcpy(&lenLE, raw.baseAddress!.advanced(by: 1), 4)
            }
            let payloadLen = Int(UInt32(littleEndian: lenLE))
            guard payloadLen >= 0, payloadLen <= 16 * 1024 * 1024,
                  let payload = DockProxyWireCodec.readExact(fd: fd, count: payloadLen) else {
                break
            }
            guard kindRaw == DockProxyFrameKind.control.rawValue,
                  let msg = try? JSONDecoder().decode(ProxyToParentControl.self, from: payload) else {
                continue
            }

            if msg.kind == .hello {
                guard let key = msg.appKey, !key.isEmpty else { break }
                let gen = msg.generation ?? 0
                let pid = msg.pid ?? 0
                boundAppKey = key
                boundGeneration = gen

                let channel = ChildChannel(appKey: key, fd: fd, generation: gen, pid: pid)
                lock.lock()
                let prev = channelsByAppKey[key]
                channelsByAppKey[key] = channel
                let pending = pendingByAppKey.removeValue(forKey: key)
                lock.unlock()

                prev?.close()
                if let pending {
                    for ctrlData in pending.controlFrames {
                        channel.send(ctrlData)
                    }
                    for (_, videoList) in pending.videoFramesByWindow {
                        for videoData in videoList {
                            channel.send(videoData)
                        }
                    }
                }
                onChildConnected?(key, pid)
                continue
            }

            if let key = boundAppKey ?? msg.appKey {
                onControlMessage?(key, msg)
            }
        }
    }

    // MARK: - Routing & Sending API

    private static func routeKey(sessionID: String, windowID: UInt32) -> String {
        "\(sessionID)::\(windowID)"
    }

    func bindWindowRoute(sessionID: String, windowID: UInt32, to appKey: String) {
        let rKey = Self.routeKey(sessionID: sessionID, windowID: windowID)
        lock.lock()
        routeBySessionWindow[rKey] = appKey
        lock.unlock()
    }

    func unbindWindowRoute(sessionID: String, windowID: UInt32) {
        let rKey = Self.routeKey(sessionID: sessionID, windowID: windowID)
        lock.lock()
        seenVideoWindows.remove(rKey)
        if let appKey = routeBySessionWindow.removeValue(forKey: rKey) {
            pendingByAppKey[appKey]?.videoFramesByWindow.removeValue(forKey: windowID)
        }
        lock.unlock()
    }

    func unbindAllRoutes(forSession sessionID: String) {
        let prefix = "\(sessionID)::"
        lock.lock()
        for key in Array(routeBySessionWindow.keys) where key.hasPrefix(prefix) {
            routeBySessionWindow.removeValue(forKey: key)
        }
        for key in Array(seenVideoWindows) where key.hasPrefix(prefix) {
            seenVideoWindows.remove(key)
        }
        lock.unlock()
    }

    func hasSeenVideo(sessionID: String, windowID: UInt32) -> Bool {
        let rKey = Self.routeKey(sessionID: sessionID, windowID: windowID)
        lock.lock()
        defer { lock.unlock() }
        return seenVideoWindows.contains(rKey)
    }

    func removeAppChannel(for appKey: String) {
        lock.lock()
        let ch = channelsByAppKey.removeValue(forKey: appKey)
        pendingByAppKey.removeValue(forKey: appKey)
        lock.unlock()
        ch?.close()
    }

    func childPID(for appKey: String) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return channelsByAppKey[appKey]?.pid
    }

    func sendControl(_ msg: ParentToProxyControl, to appKey: String) {
        guard let encoded = DockProxyWireCodec.encodeControl(msg) else { return }
        lock.lock()
        if let ch = channelsByAppKey[appKey] {
            lock.unlock()
            ch.send(encoded)
            return
        }
        var buf = pendingByAppKey[appKey] ?? PendingBuffer()
        if buf.controlFrames.count < 256 {
            buf.controlFrames.append(encoded)
        }
        pendingByAppKey[appKey] = buf
        lock.unlock()
    }

    func sendVideoPacket(_ packet: EncodedVideoPacket, to appKey: String, sessionID: String? = nil) {
        let encoded = DockProxyWireCodec.encodeVideo(packet)
        lock.lock()
        if let sessionID {
            seenVideoWindows.insert(Self.routeKey(sessionID: sessionID, windowID: packet.windowID))
        }
        if let ch = channelsByAppKey[appKey] {
            lock.unlock()
            ch.send(encoded)
            return
        }
        var buf = pendingByAppKey[appKey] ?? PendingBuffer()
        let isKeyframe = (packet.flags & 1) != 0
        var list = buf.videoFramesByWindow[packet.windowID] ?? []
        if isKeyframe {
            // Fresh IDR resets any older queued frames for this window so decode starts cleanly with zero lag.
            list.removeAll(keepingCapacity: true)
        }
        if list.count < 120 {
            list.append(encoded)
        }
        buf.videoFramesByWindow[packet.windowID] = list
        pendingByAppKey[appKey] = buf
        lock.unlock()
    }

    /// Lock-only fast path invoked directly from the Rust FFI video receive callback thread (zero `@MainActor` hop).
    /// Returns `true` if `windowID` already has an assigned `appKey` route and was forwarded/queued, or `false` if
    /// `window_topology` has not yet bound `windowID` (caller buffers briefly until topology arrives).
    func forwardVideoPacketFast(sessionID: String, packet: EncodedVideoPacket) -> Bool {
        let rKey = Self.routeKey(sessionID: sessionID, windowID: packet.windowID)
        lock.lock()
        guard let appKey = routeBySessionWindow[rKey] else {
            lock.unlock()
            return false
        }
        seenVideoWindows.insert(rKey)
        let ch = channelsByAppKey[appKey]
        lock.unlock()

        if let ch {
            ch.send(DockProxyWireCodec.encodeVideo(packet))
        } else {
            sendVideoPacket(packet, to: appKey, sessionID: sessionID)
        }
        return true
    }
}

// MARK: - Child IPC Client (`OpenUUProxy` Process)

final class DockProxyIPCClient: @unchecked Sendable {
    private let socketPath: String
    private let appKey: String
    private let generation: UInt64
    private let writeQueue = DispatchQueue(label: "ren.onekb.openuu.proxyclient.write", qos: .userInteractive)
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var isStopped = false

    var onVideoPacket: (@Sendable (EncodedVideoPacket) -> Void)?
    var onControlMessage: (@Sendable (ParentToProxyControl) -> Void)?
    var onDisconnected: (@Sendable () -> Void)?

    init(socketPath: String, appKey: String, generation: UInt64) {
        self.socketPath = socketPath
        self.appKey = appKey
        self.generation = generation
    }

    func start() {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.connectAndReadLoop()
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        let curFD = fd
        fd = -1
        lock.unlock()
        if curFD >= 0 {
            Darwin.shutdown(curFD, SHUT_RDWR)
            Darwin.close(curFD)
        }
    }

    func sendControl(_ msg: ProxyToParentControl) {
        guard let frame = DockProxyWireCodec.encodeControl(msg) else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let curFD = self.fd
            self.lock.unlock()
            guard curFD >= 0 else { return }
            _ = DockProxyWireCodec.writeAll(fd: curFD, data: frame)
        }
    }

    func sendControlSynchronously(_ msg: ProxyToParentControl) {
        guard let frame = DockProxyWireCodec.encodeControl(msg) else { return }
        writeQueue.sync {
            self.lock.lock()
            let curFD = self.fd
            self.lock.unlock()
            guard curFD >= 0 else { return }
            _ = DockProxyWireCodec.writeAll(fd: curFD, data: frame)
        }
    }

    private func connectAndReadLoop() {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            onDisconnected?()
            return
        }
        DockProxyWireCodec.disableSigPipe(fd: sock)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard utf8.count <= maxLen else {
            Darwin.close(sock)
            onDisconnected?()
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            for (idx, b) in utf8.enumerated() {
                raw[idx] = b
            }
            raw[utf8.count] = 0
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(sock)
            onDisconnected?()
            return
        }

        lock.lock()
        if isStopped {
            lock.unlock()
            Darwin.close(sock)
            return
        }
        self.fd = sock
        lock.unlock()

        // Immediately announce identity on the writeQueue so `hello` strictly precedes all subsequent input events.
        sendControl(
            ProxyToParentControl(
                kind: .hello,
                appKey: appKey,
                generation: generation,
                pid: ProcessInfo.processInfo.processIdentifier
            )
        )

        while true {
            guard let header = DockProxyWireCodec.readExact(fd: sock, count: 5) else { break }
            let kindRaw = header[0]
            var lenLE: UInt32 = 0
            _ = header.withUnsafeBytes { raw in
                memcpy(&lenLE, raw.baseAddress!.advanced(by: 1), 4)
            }
            let payloadLen = Int(UInt32(littleEndian: lenLE))
            guard payloadLen >= 0, payloadLen <= 32 * 1024 * 1024,
                  let payload = DockProxyWireCodec.readExact(fd: sock, count: payloadLen) else {
                break
            }

            if kindRaw == DockProxyFrameKind.video.rawValue {
                if let pkt = DockProxyWireCodec.decodeVideo(payload) {
                    onVideoPacket?(pkt)
                }
            } else if kindRaw == DockProxyFrameKind.control.rawValue {
                if let msg = try? JSONDecoder().decode(ParentToProxyControl.self, from: payload) {
                    onControlMessage?(msg)
                }
            }
        }

        lock.lock()
        let wasStopped = isStopped
        if fd == sock { fd = -1 }
        lock.unlock()
        Darwin.close(sock)
        if !wasStopped {
            onDisconnected?()
        }
    }
}

final class IPCProxyInputSink: ProxyInputSink {
    private let client: DockProxyIPCClient

    init(client: DockProxyIPCClient) {
        self.client = client
    }

    func sendMouse(
        windowID: UInt32,
        x: Float,
        y: Float,
        type: UInt8,
        button: UInt32,
        clickCount: UInt32,
        modifiers: UInt32
    ) {
        client.sendControl(
            ProxyToParentControl(
                kind: .mouse,
                windowID: windowID,
                x: x,
                y: y,
                mouseType: type,
                button: button,
                clickCount: clickCount,
                modifiers: modifiers
            )
        )
    }

    func sendScroll(
        windowID: UInt32,
        x: Float,
        y: Float,
        deltaX: Float,
        deltaY: Float,
        isContinuous: Bool,
        modifiers: UInt32
    ) {
        client.sendControl(
            ProxyToParentControl(
                kind: .scroll,
                windowID: windowID,
                x: x,
                y: y,
                modifiers: modifiers,
                deltaX: deltaX,
                deltaY: deltaY,
                isContinuous: isContinuous
            )
        )
    }

    func sendKey(
        windowID: UInt32,
        keyCode: UInt32,
        isDown: Bool,
        isRepeat: Bool,
        modifiers: UInt32
    ) {
        client.sendControl(
            ProxyToParentControl(
                kind: .key,
                windowID: windowID,
                modifiers: modifiers,
                keyCode: keyCode,
                isDown: isDown,
                isRepeat: isRepeat
            )
        )
    }

    func sendTextCommit(windowID: UInt32, text: String) {
        client.sendControl(
            ProxyToParentControl(
                kind: .textCommit,
                windowID: windowID,
                text: text
            )
        )
    }

    func sendResizeWindow(windowID: UInt32, width: Float, height: Float) {
        client.sendControl(
            ProxyToParentControl(
                kind: .resizeWindow,
                windowID: windowID,
                width: width,
                height: height
            )
        )
    }

    func sendFileBlob(windowID: UInt32, x: Float, y: Float, fileURL: URL) {
        client.sendControl(
            ProxyToParentControl(
                kind: .fileDrop,
                windowID: windowID,
                x: x,
                y: y,
                filePaths: [fileURL.path]
            )
        )
    }

    func requestKeyframe(windowID: UInt32) {
        guard windowID != 0 else { return }
        client.sendControl(
            ProxyToParentControl(
                kind: .requestKeyframe,
                windowID: windowID
            )
        )
    }
}
