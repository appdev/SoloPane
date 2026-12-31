import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// Small deltas keep a direct stream alive even when the desktop is still.
struct VideoStillness {
    private(set) var size: CGSize = .zero
    private(set) var quietAfter: TimeInterval = 0

    mutating func noteFrame(size: CGSize, bytes: Int, busy: Bool, now: TimeInterval) {
        guard busy || size != self.size || bytes >= 1024 else { return }
        self.size = size
        quietAfter = max(quietAfter, now + (busy ? 2 : 0.55))
    }
}

/// Real-time video stream telemetry displayed in the bottom-left Debug HUD overlay.
struct VideoStreamTelemetry: Codable, Equatable, Sendable {
    let codecName: String
    let fps: Int
    let hostFPS: Int
    let maxGapMs: Int
    let bitrateMbps: Double
    let encodedWidth: Int
    let encodedHeight: Int
    let logicalWidth: Int
    let logicalHeight: Int
    let scaleRatio: Double
    let avgDecodeMs: Double
    let lastFrameBytes: Int
    let isLastKeyframe: Bool
    let skippedBurstFrames: Int
    let updatedAt: CFAbsoluteTime
    var p50DecodeMs: Double = 0
    var p95DecodeMs: Double = 0
    var p50ScheduleLeadMs: Double = 0
    var p95ScheduleLeadMs: Double = 0
    var p50ClientTotalMs: Double = 0
    var p95ClientTotalMs: Double = 0
}

/// Thread-safe lock-protected router that enqueues incoming QUIC video packets directly onto each window's
/// dedicated `VideoDisplayRenderer` queue without hopping through `@MainActor`.
final class FastVideoRouter: @unchecked Sendable {
    private struct Entry {
        let renderer: VideoDisplayRenderer
        var width: UInt16
        var height: UInt16
        var hasSyncedWindow: Bool
    }

    private let lock = NSLock()
    private var entries: [UInt32: Entry] = [:]
    private var suppressedWindowIDs: Set<UInt32> = []
    private var isWanMode: Bool = false
    var onRequestKeyframe: (@Sendable (UInt32) -> Void)?

    func setWanJitterMode(_ enabled: Bool) {
        lock.lock()
        isWanMode = enabled
        let renderers = entries.values.map(\.renderer)
        lock.unlock()
        for r in renderers {
            r.setWanJitterMode(enabled)
        }
    }

    func renderer(for windowID: UInt32) -> VideoDisplayRenderer {
        lock.lock()
        defer { lock.unlock() }
        suppressedWindowIDs.remove(windowID)
        if let existing = entries[windowID] {
            return existing.renderer
        }
        let created = makeRendererLocked(for: windowID)
        entries[windowID] = Entry(renderer: created, width: 0, height: 0, hasSyncedWindow: false)
        return created
    }

    private func makeRendererLocked(for windowID: UInt32) -> VideoDisplayRenderer {
        let created = VideoDisplayRenderer()
        created.setWanJitterMode(isWanMode)
        let kfHandler = onRequestKeyframe
        created.onRequestKeyframe = { [weak self] in
            if let kfHandler {
                kfHandler(windowID)
            } else {
                self?.invokeKeyframeCallback(for: windowID)
            }
        }
        return created
    }

    private func invokeKeyframeCallback(for windowID: UInt32) {
        lock.lock()
        let cb = onRequestKeyframe
        lock.unlock()
        cb?(windowID)
    }

    /// Enqueues the video packet directly onto the window's renderQueue in strict FIFO order.
    /// Returns `true` until `@MainActor` confirms proxy window creation via `markWindowSynced`, or whenever dimensions change.
    func routeAndEnqueue(_ packet: EncodedVideoPacket) -> Bool {
        lock.lock()
        if suppressedWindowIDs.contains(packet.windowID) {
            lock.unlock()
            return false
        }
        var needsWindowSync = false
        let targetRenderer: VideoDisplayRenderer
        if var existing = entries[packet.windowID] {
            if !existing.hasSyncedWindow || existing.width != packet.width || existing.height != packet.height {
                existing.width = packet.width
                existing.height = packet.height
                entries[packet.windowID] = existing
                needsWindowSync = true
            }
            targetRenderer = existing.renderer
        } else {
            let created = makeRendererLocked(for: packet.windowID)
            entries[packet.windowID] = Entry(
                renderer: created,
                width: packet.width,
                height: packet.height,
                hasSyncedWindow: false
            )
            targetRenderer = created
            needsWindowSync = true
        }
        lock.unlock()

        targetRenderer.enqueue(packet: packet)
        return needsWindowSync
    }

    func markWindowSynced(windowID: UInt32, width: UInt16, height: UInt16) {
        lock.lock()
        if var existing = entries[windowID] {
            existing.hasSyncedWindow = (existing.width == width && existing.height == height)
            entries[windowID] = existing
        }
        lock.unlock()
    }

    func suppress(windowID: UInt32) {
        lock.lock()
        suppressedWindowIDs.insert(windowID)
        entries.removeValue(forKey: windowID)
        lock.unlock()
    }

    func unsuppress(windowID: UInt32) {
        lock.lock()
        suppressedWindowIDs.remove(windowID)
        if var existing = entries[windowID] {
            existing.hasSyncedWindow = false
            entries[windowID] = existing
        }
        lock.unlock()
    }

    func unsuppressAll() {
        lock.lock()
        suppressedWindowIDs.removeAll()
        for key in Array(entries.keys) {
            if var existing = entries[key] {
                existing.hasSyncedWindow = false
                entries[key] = existing
            }
        }
        lock.unlock()
    }

    func unregister(windowID: UInt32) {
        lock.lock()
        entries.removeValue(forKey: windowID)
        lock.unlock()
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        suppressedWindowIDs.removeAll()
        lock.unlock()
    }
}

/// Pure state machine deciding when `VideoDisplayRenderer` must flush its `AVSampleBufferVideoRenderer`,
/// drop stale non-keyframe P-frames while waiting for a fresh IDR, or request a wake keyframe (#53).
struct VideoDecoderRecoveryState {
    private(set) var awaitingKeyframeAfterFlush: Bool = true

    enum FrameDecision: Equatable {
        case enqueue(flushFirst: Bool, displayImmediately: Bool)
        case dropAndRequestKeyframe(flushFirst: Bool)
    }

    mutating func noteExplicitFlush() {
        awaitingKeyframeAfterFlush = true
    }

    mutating func evaluateIncomingFrame(
        isKeyframe: Bool,
        isFirstScheduledFrame: Bool,
        rendererFailed: Bool,
        requiresFlushToResume: Bool,
        shouldFlushForBacklog: Bool
    ) -> FrameDecision {
        let unhealthy = rendererFailed || requiresFlushToResume
        if unhealthy {
            awaitingKeyframeAfterFlush = true
        }

        if awaitingKeyframeAfterFlush && !isKeyframe {
            return .dropAndRequestKeyframe(flushFirst: unhealthy)
        }

        let wasAwaiting = awaitingKeyframeAfterFlush
        if isKeyframe {
            awaitingKeyframeAfterFlush = false
        }
        let flushFirst = unhealthy || shouldFlushForBacklog
        let displayImmediately = isFirstScheduledFrame || wasAwaiting || unhealthy
        return .enqueue(flushFirst: flushFirst, displayImmediately: displayImmediately)
    }

    static func shouldRequestKeyframeOnWake(
        rendererFailed: Bool,
        requiresFlushToResume: Bool,
        lastFrameArrivalAt: CFAbsoluteTime,
        now: CFAbsoluteTime,
        idleThresholdSec: Double
    ) -> (needsFlush: Bool, requestKeyframe: Bool) {
        if rendererFailed || requiresFlushToResume {
            return (needsFlush: true, requestKeyframe: true)
        }
        if idleThresholdSec <= 0 || lastFrameArrivalAt <= 0 || (now - lastFrameArrivalAt) >= idleThresholdSec {
            return (needsFlush: false, requestKeyframe: true)
        }
        return (needsFlush: false, requestKeyframe: false)
    }
}

/// 解码链断掉后渲染器状态仍显示正常，画面却停住不动，只有坏帧计数会一直涨。
struct CorruptFrameMonitor {
    private var seen = 0
    private var recoveredAt: CFAbsoluteTime = 0
    /// 清空前的坏帧会晚一点才计入，恢复后第一次读数只作新的起点。
    private var needsBaseline = false

    /// 返回 true 时应清空解码器并请求关键帧。正在等关键帧时不重复请求。
    mutating func shouldRecover(corrupted: Int, awaitingKeyframe: Bool, now: CFAbsoluteTime) -> Bool {
        if awaitingKeyframe {
            needsBaseline = true
            return false
        }
        if needsBaseline || corrupted < seen {
            needsBaseline = false
            seen = corrupted
        }
        guard corrupted > seen, now - recoveredAt >= 1 else { return false }
        seen = corrupted
        recoveredAt = now
        needsBaseline = true
        return true
    }
}

/// Pure host-PTS-aware VSync frame pacer for `VideoDisplayRenderer`.
/// - Restores the Host's original frame cadence using `packet.timestampUS` deltas instead of fixed steps.
/// - Guarantees adjacent frames are separated by at least one client display refresh interval (`displayRefreshIntervalSec`)
///   so burst-arriving frames do not collide into the same VSync and get dropped by `AVSampleBufferDisplayLayer`.
/// - Gently drains accumulated backlog above `initialLeadSec` (never below one refresh interval) so transient
///   jitter cannot permanently ratchet latency upward, while capping lead at `maxJitterLeadSec`.
struct VideoFramePacer {
    static let initialLeadSec: Double = 0.002
    static let directMaxJitterLeadSec: Double = 0.033
    static let wanRelayMaxJitterLeadSec: Double = 0.075
    private static let maxValidHostDeltaSec: Double = 0.500
    private static let drainFactor: Double = 0.20

    struct ScheduleDecision: Equatable {
        let scheduledSec: Double
        let isFirstScheduledFrame: Bool
        let shouldFlushForBacklog: Bool
    }

    private(set) var isWanJitterMode: Bool = false
    private(set) var maxJitterLeadSec: Double = VideoFramePacer.directMaxJitterLeadSec
    private(set) var displayRefreshIntervalSec: Double = 1.0 / 60.0
    private(set) var lastScheduledPTS: Double = 0
    private(set) var lastHostTimestampUS: UInt64 = 0

    mutating func setWanJitterMode(_ enabled: Bool) {
        isWanJitterMode = enabled
        maxJitterLeadSec = enabled ? Self.wanRelayMaxJitterLeadSec : Self.directMaxJitterLeadSec
    }

    mutating func setDisplayRefreshRate(hz: Int) {
        let clampedHz = max(30, min(240, hz > 0 ? hz : 60))
        displayRefreshIntervalSec = 1.0 / Double(clampedHz)
    }

    mutating func reset() {
        lastScheduledPTS = 0
        lastHostTimestampUS = 0
    }

    mutating func schedule(
        nowSec: Double,
        hostTimestampUS: UInt64,
        isKeyframe: Bool
    ) -> ScheduleDecision {
        let isFirst = (lastScheduledPTS == 0)
        let baselineSec = nowSec + Self.initialLeadSec
        let minStep = displayRefreshIntervalSec
        // Cap single-frame pacing step so sparse-stream bursts (e.g. 15-20 fps arriving together)
        // spread across consecutive display refreshes instead of saturating maxJitterLeadSec on frame #2.
        let maxStep = max(minStep, min(0.050, maxJitterLeadSec * 0.68))

        let desiredStep: Double
        if lastHostTimestampUS > 0 && hostTimestampUS > lastHostTimestampUS {
            let hostDeltaSec = Double(hostTimestampUS - lastHostTimestampUS) / 1_000_000.0
            if hostDeltaSec <= Self.maxValidHostDeltaSec {
                desiredStep = min(maxStep, max(minStep, hostDeltaSec))
            } else {
                desiredStep = minStep
            }
        } else {
            desiredStep = minStep
        }

        let scheduledSec: Double
        var shouldFlushForBacklog = false
        let backlog = max(0, lastScheduledPTS - nowSec)
        let flushThreshold = maxJitterLeadSec * 0.72

        if isFirst {
            scheduledSec = baselineSec
        } else if isKeyframe && backlog > flushThreshold {
            // Fresh IDR keyframe arrived while old burst frames are queued: jump directly to present.
            shouldFlushForBacklog = true
            scheduledSec = baselineSec
        } else {
            let projectedPTS = lastScheduledPTS + desiredStep
            if projectedPTS <= baselineSec {
                scheduledSec = baselineSec
            } else {
                let excessLead = projectedPTS - baselineSec
                let drain = min(desiredStep - minStep, excessLead * Self.drainFactor)
                let step = desiredStep - drain
                scheduledSec = max(lastScheduledPTS, min(nowSec + maxJitterLeadSec, lastScheduledPTS + step))
            }
        }

        lastScheduledPTS = scheduledSec
        if hostTimestampUS > 0 {
            lastHostTimestampUS = hostTimestampUS
        }
        return ScheduleDecision(
            scheduledSec: scheduledSec,
            isFirstScheduledFrame: isFirst,
            shouldFlushForBacklog: shouldFlushForBacklog
        )
    }
}

/// Hardware-accelerated H.264/HEVC renderer backed by `AVSampleBufferDisplayLayer` with a Client-clock VSync Frame Pacer.
/// - Drives `displayLayer.controlTimebase` strictly from the Client Mac's local `CMClockGetHostTimeClock()` (rate = 1.0),
///   completely decoupling playback from the Host Mac's boot clock (zero clock-drift stalls).
/// - Paces packet bursts using Host `timestampUS` deltas with a minimum 1-refresh spacing (capped at `50ms` direct / `75ms` WAN relay)
///   so burst frames land on consecutive VSyncs instead of colliding and getting dropped by the display layer.
final class VideoDisplayRenderer: @unchecked Sendable {
    private struct AccessUnitSlices {
        var ranges: [Range<Int>]
        var totalAVCCLen: Int
        var isIDR: Bool
    }

    let displayLayer = AVSampleBufferDisplayLayer()
    private nonisolated(unsafe) var sbRenderer: AVSampleBufferVideoRenderer?
    private nonisolated(unsafe) var controlTimebase: CMTimebase?
    private var isConfiguredOnMainActor: Bool = false
    private var recoveryState = VideoDecoderRecoveryState()
    private nonisolated(unsafe) var rendererObservers: [NSObjectProtocol] = []
    private var cachedGopPackets: [EncodedVideoPacket] = []
    private var sawPacketBeforeKeyframe: Bool = false
    private var lastKeyframeRequestAt: CFAbsoluteTime = 0
    private var framePacer = VideoFramePacer()
    private var formatDescription: CMVideoFormatDescription?
    private var lastVPS: Data?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var lastCodec: UInt8 = 0
    @MainActor private(set) var enhanceLevel: VideoEnhanceLevel = .off
    @MainActor var onStillImageChanged: (@MainActor @Sendable (CGSize?) -> Void)?
    private var stillness = VideoStillness()
    private var reportedStill = false
    private var checkingStillness = false

    // Keep one delayed check per active stream, including when capture stops completely.
    private func trackStillness(size: CGSize, bytes: Int, busy: Bool) {
        let now = CACurrentMediaTime()
        stillness.noteFrame(size: size, bytes: bytes, busy: busy, now: now)
        if reportedStill {
            guard stillness.quietAfter > now else { return }
            reportedStill = false
            DispatchQueue.main.async { [weak self] in self?.onStillImageChanged?(nil) }
        }
        if !checkingStillness { checkStillness() }
    }

    private func checkStillness() {
        let delay = stillness.quietAfter - CACurrentMediaTime()
        checkingStillness = delay > 0
        if checkingStillness {
            renderQueue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkStillness() }
        } else if let renderer = sbRenderer, renderer.isReadyForMoreMediaData, renderer.status == .rendering {
            let size = stillness.size
            reportedStill = true
            DispatchQueue.main.async { [weak self] in self?.onStillImageChanged?(size) }
        }
    }

    /// Enables or disables GPU luminance sharpening on `displayLayer` without interrupting hardware decode.
    @MainActor
    func setEnhanceLevel(_ level: VideoEnhanceLevel) {
        guard level != enhanceLevel else { return }
        enhanceLevel = level
        if let filter = MetalVideoEnhancer.makeLayerSharpenFilter(level: level) {
            displayLayer.filters = [filter]
        } else {
            displayLayer.filters = nil
        }
    }
    private let renderQueue = DispatchQueue(label: "ren.onekb.openuu.render", qos: .userInteractive)

    func setDisplayRefreshRate(hz: Int) {
        renderQueue.async { [weak self] in self?.framePacer.setDisplayRefreshRate(hz: hz) }
    }

    var onTelemetryUpdated: ((VideoStreamTelemetry) -> Void)?
    var onRequestKeyframe: (@Sendable () -> Void)?
    private var corruptMonitor = CorruptFrameMonitor()
    private var corruptCheckPending = false
    private var statsWindowStartAt: CFAbsoluteTime = 0
    private var statsFramesInWindow: Int = 0
    private var statsBytesInWindow: Int = 0
    private var statsDecodeMsSum: Double = 0
    private var statsSkippedFrames: Int = 0
    private var lastFrameArrivalAt: CFAbsoluteTime = 0
    private var maxGapMsInWindow: Int = 0
    private var windowFirstHostPTSUS: UInt64 = 0
    private var windowLastHostPTSUS: UInt64 = 0
    private var lastTelemetrySnapshot: VideoStreamTelemetry?
    // Phase 0 latency instrumentation: per-frame client recv -> decode -> display schedule P50/P95.
    private var latencyLogWindowStartAt: CFAbsoluteTime = 0
    private var recvQueueWaitSamplesMs: [Double] = []
    private var decodeSamplesMs: [Double] = []
    private var scheduleLeadSamplesMs: [Double] = []
    private var clientTotalSamplesMs: [Double] = []

    private static func percentileMs(_ sorted: [Double], pct: Int) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = (sorted.count - 1) * pct / 100
        return sorted[idx]
    }

    init() {
        displayLayer.backgroundColor = CGColor.clear
        displayLayer.minificationFilter = .trilinear
        displayLayer.magnificationFilter = .linear
        displayLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
        let sel = NSSelectorFromString("sampleBufferRenderer")
        if displayLayer.responds(to: sel),
           let unmanaged = displayLayer.perform(sel) {
            sbRenderer = unmanaged.takeUnretainedValue() as? AVSampleBufferVideoRenderer
        }
        setupClientClockTimebase()
    }

    deinit {
        for obs in rendererObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func setupClientClockTimebase() {
        var tb: CMTimebase?
        let hostClock = CMClockGetHostTimeClock()
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: hostClock,
            timebaseOut: &tb
        ) == noErr, let tb {
            CMTimebaseSetTime(tb, time: CMClockGetTime(hostClock))
            CMTimebaseSetRate(tb, rate: 1.0)
            controlTimebase = tb
        }
    }

    @MainActor
    func configureOnMainActor() {
        displayLayer.videoGravity = .resize
        displayLayer.backgroundColor = CGColor.clear
        displayLayer.minificationFilter = .trilinear
        displayLayer.magnificationFilter = .linear
        let screen = NSScreen.main ?? NSScreen.screens.first
        displayLayer.contentsScale = screen?.backingScaleFactor ?? 2.0
        let refreshHz = screen?.maximumFramesPerSecond ?? 60
        nonisolated(unsafe) let renderer = displayLayer.sampleBufferRenderer
        sbRenderer = renderer
        installRendererHealthObservers(for: renderer)
        if let tb = controlTimebase {
            displayLayer.controlTimebase = tb
        }
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.sbRenderer = renderer
            self.framePacer.setDisplayRefreshRate(hz: refreshHz)
            let wasConfigured = self.isConfiguredOnMainActor
            self.isConfiguredOnMainActor = true
            if !wasConfigured {
                if !self.cachedGopPackets.isEmpty {
                    self.framePacer.reset()
                    let snapshot = self.cachedGopPackets
                    self.cachedGopPackets.removeAll()
                    for pkt in snapshot {
                        self.processAnnexB(packet: pkt, cachePacket: false, receivedAt: CFAbsoluteTimeGetCurrent())
                    }
                } else if self.sawPacketBeforeKeyframe {
                    self.maybeRequestKeyframe(now: CFAbsoluteTimeGetCurrent())
                }
            }
        }
    }

    private func installRendererHealthObservers(for renderer: AVSampleBufferVideoRenderer) {
        for obs in rendererObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        rendererObservers.removeAll()

        let nc = NotificationCenter.default
        let flushObs = nc.addObserver(
            forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
            object: renderer,
            queue: nil
        ) { [weak self] _ in
            self?.handleRendererHealthNotification()
        }
        let failObs = nc.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: renderer,
            queue: nil
        ) { [weak self] _ in
            self?.handleRendererHealthNotification()
        }
        rendererObservers = [flushObs, failObs]
    }

    private func handleRendererHealthNotification() {
        renderQueue.async { [weak self] in
            guard let self, let renderer = self.sbRenderer else { return }
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                self.framePacer.reset()
                self.cachedGopPackets.removeAll(keepingCapacity: true)
                self.recoveryState.noteExplicitFlush()
                renderer.flush()
                self.maybeRequestKeyframe(now: CFAbsoluteTimeGetCurrent(), force: true)
            }
        }
    }

    func flushAndRequestKeyframe() {
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.framePacer.reset()
            self.cachedGopPackets.removeAll(keepingCapacity: true)
            self.recoveryState.noteExplicitFlush()
            self.sbRenderer?.flush()
            self.maybeRequestKeyframe(now: CFAbsoluteTimeGetCurrent(), force: true)
        }
    }

    /// Called when a remote window is deminiaturized from the Dock, unoccluded, or refocused after sitting
    /// in the background (#53). Immediately flushes if the hardware decoder lost its reference state during
    /// App Nap / backgrounding (keeping the last displayed image on screen to avoid a black flash), or requests
    /// a fresh IDR keyframe when the stream has been idle beyond `idleThresholdSec`.
    func refreshAfterWindowWake(idleThresholdSec: Double = 1.2) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let failed = (self.sbRenderer?.status == .failed)
            let requiresFlush = (self.sbRenderer?.requiresFlushToResumeDecoding == true)
            let action = VideoDecoderRecoveryState.shouldRequestKeyframeOnWake(
                rendererFailed: failed,
                requiresFlushToResume: requiresFlush,
                lastFrameArrivalAt: self.lastFrameArrivalAt,
                now: now,
                idleThresholdSec: idleThresholdSec
            )
            if action.needsFlush {
                self.framePacer.reset()
                self.cachedGopPackets.removeAll(keepingCapacity: true)
                self.recoveryState.noteExplicitFlush()
                self.sbRenderer?.flush()
                self.maybeRequestKeyframe(now: now, force: true)
            } else if action.requestKeyframe {
                self.framePacer.reset()
                self.maybeRequestKeyframe(now: now, force: false)
            }
        }
    }

    private func maybeRequestKeyframe(now: CFAbsoluteTime, force: Bool = false) {
        if !force && (now - lastKeyframeRequestAt) < 0.35 {
            return
        }
        lastKeyframeRequestAt = now
        onRequestKeyframe?()
    }

    func setWanJitterMode(_ enabled: Bool) {
        renderQueue.async { [weak self] in
            // Keep 75 ms pacing buffer on WAN Relay to absorb cellular/relay bursts,
            // and 50 ms on direct paths (LAN & WAN Direct) so 2-3 frame bursts spread cleanly across 60 Hz refreshes.
            self?.framePacer.setWanJitterMode(enabled)
        }
    }

    func enqueue(packet: EncodedVideoPacket) {
        let receivedAt = CFAbsoluteTimeGetCurrent()
        renderQueue.async { [weak self] in
            self?.processAnnexB(packet: packet, cachePacket: true, receivedAt: receivedAt)
        }
    }

    private func processAnnexB(packet: EncodedVideoPacket, cachePacket: Bool, receivedAt: CFAbsoluteTime) {
        let startTime = CFAbsoluteTimeGetCurrent()
        let data = packet.data
        let ranges = splitAnnexBRanges(data)
        guard !ranges.isEmpty else { return }

        let isHEVC = (packet.codec == 2)
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var accessUnits: [AccessUnitSlices] = []
        accessUnits.reserveCapacity(2)

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for range in ranges {
                guard range.lowerBound < range.upperBound else { continue }
                let firstByte = base[range.lowerBound]
                if isHEVC {
                    let naluType = (firstByte >> 1) & 0x3F
                    switch naluType {
                    case 32:
                        vps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 33:
                        sps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 34:
                        pps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 0...9, 16...21:
                        let sliceIsIDR = (16...21).contains(naluType)
                        // ITU-T H.265 §7.3.6.1: MSB of byte 2 (immediately after 2-byte NALU header) is
                        // `first_slice_segment_in_pic_flag` (1 = starts a new picture / Access Unit).
                        let startsNewPic = range.count < 3 || (base[range.lowerBound + 2] & 0x80) != 0
                        if accessUnits.isEmpty || startsNewPic || accessUnits[accessUnits.count - 1].isIDR != sliceIsIDR {
                            accessUnits.append(
                                AccessUnitSlices(
                                    ranges: [range],
                                    totalAVCCLen: 4 + range.count,
                                    isIDR: sliceIsIDR
                                )
                            )
                        } else {
                            accessUnits[accessUnits.count - 1].ranges.append(range)
                            accessUnits[accessUnits.count - 1].totalAVCCLen += 4 + range.count
                        }
                    default:
                        break
                    }
                } else {
                    let naluType = firstByte & 0x1F
                    switch naluType {
                    case 7:
                        sps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 8:
                        pps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 1, 5:
                        let sliceIsIDR = (naluType == 5)
                        // ITU-T H.264 §7.3.3: MSB of byte 1 (immediately after 1-byte NALU header) is
                        // Exp-Golomb `first_mb_in_slice == 0` (leading `1` bit = starts a new picture / Access Unit).
                        let startsNewPic = range.count < 2 || (base[range.lowerBound + 1] & 0x80) != 0
                        if accessUnits.isEmpty || startsNewPic || accessUnits[accessUnits.count - 1].isIDR != sliceIsIDR {
                            accessUnits.append(
                                AccessUnitSlices(
                                    ranges: [range],
                                    totalAVCCLen: 4 + range.count,
                                    isIDR: sliceIsIDR
                                )
                            )
                        } else {
                            accessUnits[accessUnits.count - 1].ranges.append(range)
                            accessUnits[accessUnits.count - 1].totalAVCCLen += 4 + range.count
                        }
                    default:
                        break
                    }
                }
            }
        }

        if isHEVC {
            if let vps, let sps, let pps,
               (vps != lastVPS || sps != lastSPS || pps != lastPPS || lastCodec != 2 || formatDescription == nil) {
                lastVPS = vps
                lastSPS = sps
                lastPPS = pps
                lastCodec = 2
                formatDescription = makeHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            }
        } else {
            if let sps, let pps,
               (sps != lastSPS || pps != lastPPS || lastCodec != 1 || formatDescription == nil) {
                lastVPS = nil
                lastSPS = sps
                lastPPS = pps
                lastCodec = 1
                formatDescription = makeH264FormatDescription(sps: sps, pps: pps)
            }
        }

        let hasInlineIDR = accessUnits.contains(where: \.isIDR)
        if cachePacket && !isConfiguredOnMainActor {
            let isKey = ((packet.flags & 0x01) != 0) || hasInlineIDR
            if isKey {
                cachedGopPackets.removeAll(keepingCapacity: true)
                cachedGopPackets.append(packet)
                sawPacketBeforeKeyframe = false
            } else if !cachedGopPackets.isEmpty && cachedGopPackets.count < 24 {
                cachedGopPackets.append(packet)
            } else if cachedGopPackets.isEmpty && !accessUnits.isEmpty {
                sawPacketBeforeKeyframe = true
            }
        }

        guard isConfiguredOnMainActor else {
            return
        }

        guard let formatDesc = formatDescription else {
            if !accessUnits.isEmpty {
                maybeRequestKeyframe(now: startTime)
            }
            return
        }

        guard !accessUnits.isEmpty else {
            return
        }

        var lastScheduleLeadMs: Double = 0
        for au in accessUnits where au.totalAVCCLen > 0 && !au.ranges.isEmpty {
            lastScheduleLeadMs = enqueueAccessUnit(
                au,
                data: data,
                formatDesc: formatDesc,
                hostTimestampUS: packet.timestampUS,
                packetIsKeyframe: ((packet.flags & 0x01) != 0) || au.isIDR,
                startTime: startTime
            )
        }

        let endTime = CFAbsoluteTimeGetCurrent()
        let recvQueueWaitMs = max(0, (startTime - receivedAt) * 1000.0)
        let decodeMs = max(0, (endTime - startTime) * 1000.0)
        let size = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let busy = recvQueueWaitMs + decodeMs > 8 || sbRenderer?.isReadyForMoreMediaData == false
        trackStillness(size: CGSize(width: Int(size.width), height: Int(size.height)),
                       bytes: data.count, busy: busy)
        recordFrameTelemetry(
            packet: packet,
            formatDesc: formatDesc,
            recvQueueWaitMs: recvQueueWaitMs,
            decodeMs: decodeMs,
            scheduleLeadMs: lastScheduleLeadMs,
            wasSuppressed: false,
            now: endTime
        )
    }

    @discardableResult
    private func enqueueAccessUnit(
        _ au: AccessUnitSlices,
        data: Data,
        formatDesc: CMVideoFormatDescription,
        hostTimestampUS: UInt64,
        packetIsKeyframe: Bool,
        startTime: CFAbsoluteTime
    ) -> Double {
        let totalAVCCLen = au.totalAVCCLen
        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalAVCCLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalAVCCLen,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return 0 }

        var dstPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: nil,
            dataPointerOut: &dstPtr
        ) == kCMBlockBufferNoErr, let dstPtr else { return 0 }

        data.withUnsafeBytes { rawBuf in
            guard let srcBase = rawBuf.baseAddress else { return }
            var writeOffset = 0
            for range in au.ranges {
                let naluLen = range.count
                var lenBE = UInt32(naluLen).bigEndian
                memcpy(dstPtr.advanced(by: writeOffset), &lenBE, 4)
                writeOffset += 4
                memcpy(dstPtr.advanced(by: writeOffset), srcBase.advanced(by: range.lowerBound), naluLen)
                writeOffset += naluLen
            }
        }

        let nowSec = controlTimebase.map { CMTimebaseGetTime($0).seconds }
            ?? CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let pace = framePacer.schedule(
            nowSec: nowSec,
            hostTimestampUS: hostTimestampUS,
            isKeyframe: packetIsKeyframe
        )
        let scheduledSec = pace.scheduledSec
        let isFirstFrame = pace.isFirstScheduledFrame
        let shouldFlushBeforeEnqueue = pace.shouldFlushForBacklog

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: scheduledSec, preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = totalAVCCLen
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return 0 }

        guard let renderer = sbRenderer else { return 0 }
        let decision = recoveryState.evaluateIncomingFrame(
            isKeyframe: packetIsKeyframe,
            isFirstScheduledFrame: isFirstFrame,
            rendererFailed: renderer.status == .failed,
            requiresFlushToResume: renderer.requiresFlushToResumeDecoding,
            shouldFlushForBacklog: shouldFlushBeforeEnqueue
        )

        switch decision {
        case .dropAndRequestKeyframe(let flushFirst):
            if flushFirst {
                renderer.flush()
            }
            framePacer.reset()
            maybeRequestKeyframe(now: startTime)
            return 0

        case .enqueue(let flushFirst, let displayImmediately):
            if flushFirst {
                renderer.flush()
            }
            if displayImmediately,
               let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
            renderer.enqueue(sampleBuffer)
            scheduleCorruptFrameCheck()
        }
        return max(0, (scheduledSec - nowSec) * 1000.0)
    }

    /// 最后一帧也可能解坏，所以送帧后延时检查，不等下一帧。
    private func scheduleCorruptFrameCheck() {
        guard #available(macOS 14.4, *), !corruptCheckPending else { return }
        corruptCheckPending = true
        renderQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            guard let renderer = self.sbRenderer else {
                self.corruptCheckPending = false
                return
            }
            renderer.loadVideoPerformanceMetrics { [weak self] metrics in
                let corrupted = metrics?.numberOfCorruptedFrames
                self?.renderQueue.async { [weak self] in
                    guard let self else { return }
                    self.corruptCheckPending = false
                    guard let corrupted else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    if self.corruptMonitor.shouldRecover(
                        corrupted: corrupted,
                        awaitingKeyframe: self.recoveryState.awaitingKeyframeAfterFlush,
                        now: now
                    ) {
                        OpenUULogger.shared.warn("VIDEO", "decoder output corrupted, requesting keyframe total=\(corrupted)")
                        self.flushAndRequestKeyframe()
                    }
                }
            }
        }
    }

    private func recordFrameTelemetry(
        packet: EncodedVideoPacket,
        formatDesc: CMVideoFormatDescription,
        recvQueueWaitMs: Double,
        decodeMs: Double,
        scheduleLeadMs: Double,
        wasSuppressed: Bool,
        now: CFAbsoluteTime
    ) {
        if statsWindowStartAt == 0 {
            statsWindowStartAt = now
        }
        if latencyLogWindowStartAt == 0 {
            latencyLogWindowStartAt = now
        }
        let clientTotalMs = recvQueueWaitMs + decodeMs + scheduleLeadMs
        if decodeSamplesMs.count < 512 {
            recvQueueWaitSamplesMs.append(recvQueueWaitMs)
            decodeSamplesMs.append(decodeMs)
            scheduleLeadSamplesMs.append(scheduleLeadMs)
            clientTotalSamplesMs.append(clientTotalMs)
        }
        if now - latencyLogWindowStartAt >= 5.0, !decodeSamplesMs.isEmpty {
            let qSorted = recvQueueWaitSamplesMs.sorted()
            let dSorted = decodeSamplesMs.sorted()
            let sSorted = scheduleLeadSamplesMs.sorted()
            let tSorted = clientTotalSamplesMs.sorted()
            let modeLabel = framePacer.isWanJitterMode ? "relay" : "direct"
            let encoded = CMVideoFormatDescriptionGetDimensions(formatDesc)
            OpenUULogger.shared.info(
                "LATENCY",
                "client_render win=\(packet.windowID) mode=\(modeLabel) frames=\(dSorted.count) " +
                    "encoded=\(encoded.width)x\(encoded.height) logical=\(packet.width / 2)x\(packet.height / 2) " +
                    "q_p50_ms=\(String(format: "%.2f", Self.percentileMs(qSorted, pct: 50))) " +
                    "q_p95_ms=\(String(format: "%.2f", Self.percentileMs(qSorted, pct: 95))) " +
                    "dec_p50_ms=\(String(format: "%.2f", Self.percentileMs(dSorted, pct: 50))) " +
                    "dec_p95_ms=\(String(format: "%.2f", Self.percentileMs(dSorted, pct: 95))) " +
                    "sched_p50_ms=\(String(format: "%.2f", Self.percentileMs(sSorted, pct: 50))) " +
                    "sched_p95_ms=\(String(format: "%.2f", Self.percentileMs(sSorted, pct: 95))) " +
                    "total_p50_ms=\(String(format: "%.2f", Self.percentileMs(tSorted, pct: 50))) " +
                    "total_p95_ms=\(String(format: "%.2f", Self.percentileMs(tSorted, pct: 95)))"
            )
            recvQueueWaitSamplesMs.removeAll(keepingCapacity: true)
            decodeSamplesMs.removeAll(keepingCapacity: true)
            scheduleLeadSamplesMs.removeAll(keepingCapacity: true)
            clientTotalSamplesMs.removeAll(keepingCapacity: true)
            latencyLogWindowStartAt = now
        }
        if lastFrameArrivalAt > 0 {
            let gapMs = Int(round(max(0, (now - lastFrameArrivalAt) * 1000.0)))
            if gapMs < 1500 {
                maxGapMsInWindow = max(maxGapMsInWindow, gapMs)
            }
        }
        lastFrameArrivalAt = now
        if packet.timestampUS > 0 {
            if windowFirstHostPTSUS == 0 {
                windowFirstHostPTSUS = packet.timestampUS
            }
            windowLastHostPTSUS = packet.timestampUS
        }
        statsFramesInWindow += 1
        statsBytesInWindow += packet.data.count
        statsDecodeMsSum += decodeMs
        if wasSuppressed {
            statsSkippedFrames += 1
        }

        let elapsed = now - statsWindowStartAt
        guard elapsed >= 0.45 else { return }

        let fps = Int(round(Double(statsFramesInWindow) / elapsed))
        let hostFPS: Int
        if windowLastHostPTSUS > windowFirstHostPTSUS && statsFramesInWindow > 1 {
            let hostSpanSec = Double(windowLastHostPTSUS - windowFirstHostPTSUS) / 1_000_000.0
            hostFPS = hostSpanSec > 0.05 ? Int(round(Double(statsFramesInWindow - 1) / hostSpanSec)) : fps
        } else {
            hostFPS = fps
        }
        let bitrateMbps = (Double(statsBytesInWindow) * 8.0) / (elapsed * 1_000_000.0)
        let avgDecodeMs = statsFramesInWindow > 0 ? (statsDecodeMsSum / Double(statsFramesInWindow)) : decodeMs
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let encW = Int(dims.width)
        let encH = Int(dims.height)
        let logW = max(1, Int(packet.width) / 2)
        let logH = max(1, Int(packet.height) / 2)
        let scale = Double(encW) / Double(logW)

        let decSorted = decodeSamplesMs.sorted()
        let schedSorted = scheduleLeadSamplesMs.sorted()
        let totalSorted = clientTotalSamplesMs.sorted()
        let snapshot = VideoStreamTelemetry(
            codecName: packet.codec == 2 ? "HEVC" : "H.264",
            fps: fps,
            hostFPS: hostFPS,
            maxGapMs: maxGapMsInWindow,
            bitrateMbps: bitrateMbps,
            encodedWidth: encW,
            encodedHeight: encH,
            logicalWidth: logW,
            logicalHeight: logH,
            scaleRatio: scale,
            avgDecodeMs: avgDecodeMs,
            lastFrameBytes: packet.data.count,
            isLastKeyframe: (packet.flags & 0x01) != 0,
            skippedBurstFrames: statsSkippedFrames,
            updatedAt: now,
            p50DecodeMs: Self.percentileMs(decSorted, pct: 50),
            p95DecodeMs: Self.percentileMs(decSorted, pct: 95),
            p50ScheduleLeadMs: Self.percentileMs(schedSorted, pct: 50),
            p95ScheduleLeadMs: Self.percentileMs(schedSorted, pct: 95),
            p50ClientTotalMs: Self.percentileMs(totalSorted, pct: 50),
            p95ClientTotalMs: Self.percentileMs(totalSorted, pct: 95)
        )
        lastTelemetrySnapshot = snapshot
        statsWindowStartAt = now
        statsFramesInWindow = 0
        statsBytesInWindow = 0
        statsDecodeMsSum = 0
        maxGapMsInWindow = 0
        windowFirstHostPTSUS = 0
        windowLastHostPTSUS = 0

        if let cb = onTelemetryUpdated {
            cb(snapshot)
        }
    }

    /// Scans Annex-B start codes (`00 00 00 01` or `00 00 01`) directly over the raw buffer pointer
    /// without allocating intermediate `[UInt8]` or `[Data]` slices.
    private func splitAnnexBRanges(_ data: Data) -> [Range<Int>] {
        var result: [Range<Int>] = []
        result.reserveCapacity(4)
        data.withUnsafeBytes { rawBuf in
            guard let bytes = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var i = 0
            var naluStart: Int?

            while i + 2 < count {
                if bytes[i] == 0 && bytes[i + 1] == 0 {
                    let is4Byte = (i + 3 < count) && bytes[i + 2] == 0 && bytes[i + 3] == 1
                    let is3Byte = !is4Byte && bytes[i + 2] == 1
                    if is4Byte || is3Byte {
                        if let start = naluStart, start < i {
                            result.append(start..<i)
                        }
                        i += is4Byte ? 4 : 3
                        naluStart = i
                        continue
                    }
                }
                i += 1
            }
            if let start = naluStart, start < count {
                result.append(start..<count)
            }
        }
        return result
    }

    private func makeHEVCFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let ptrs: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                }
            }
        }
        guard status == noErr, let desc else { return nil }
        return ensureColorSpaceExtensions(desc, codecType: kCMVideoCodecType_HEVC)
    }

    private func makeH264FormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let ptrs: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr, let desc else { return nil }
        return ensureColorSpaceExtensions(desc, codecType: kCMVideoCodecType_H264)
    }

    /// Preserves VUI-signaled colorimetry & range when present (from updated Hosts), and fills in canonical
    /// sRGB / ITU-R BT.709 / Full-Range metadata when connecting to an older Host whose SPS lacks VUI tags.
    private func ensureColorSpaceExtensions(
        _ baseDesc: CMVideoFormatDescription,
        codecType: CMVideoCodecType
    ) -> CMVideoFormatDescription {
        let rawExts = (CMFormatDescriptionGetExtensions(baseDesc) as? [CFString: Any]) ?? [:]
        let hadExplicitVUI = rawExts[kCMFormatDescriptionExtension_ColorPrimaries] != nil &&
            rawExts[kCMFormatDescriptionExtension_TransferFunction] != nil &&
            rawExts[kCMFormatDescriptionExtension_YCbCrMatrix] != nil
        if hadExplicitVUI {
            return baseDesc
        }

        var merged = rawExts
        if merged[kCMFormatDescriptionExtension_ColorPrimaries] == nil {
            merged[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        }
        if merged[kCMFormatDescriptionExtension_TransferFunction] == nil {
            merged[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_sRGB
        }
        if merged[kCMFormatDescriptionExtension_YCbCrMatrix] == nil {
            merged[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }

        let dims = CMVideoFormatDescriptionGetDimensions(baseDesc)
        var enriched: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: dims.width,
            height: dims.height,
            extensions: merged as CFDictionary,
            formatDescriptionOut: &enriched
        )
        return (status == noErr && enriched != nil) ? enriched! : baseDesc
    }
}
