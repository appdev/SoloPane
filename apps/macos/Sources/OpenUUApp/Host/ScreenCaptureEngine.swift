import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import VideoToolbox

enum WindowStreamActivityState: Sendable { case active, background, paused }

struct WindowBitrateShare: Equatable, Sendable {
    let priority: Bool
    let totalWeight: Int
}

extension StreamNetworkTier {
    var prefersHEVC: Bool {
        self != .lan
    }

    func audioBitrate(videoBudget: RelayStreamBudget? = nil) -> Int {
        switch self {
        case .lan: return 128_000
        case .wanRelay: return 64_000
        case .wanDirect:
            // Audio shares the constrained path even when video is stalled.
            if let videoBudget, videoBudget.maxBitrateKbps <= 300 { return 64_000 }
            return 96_000
        }
    }
}

enum StreamQualityMode: UInt32, CaseIterable, Identifiable, Sendable, Equatable {
    case auto = 0
    case high = 1
    case locked = 5
    case balanced = 2
    case smooth = 3
    case low = 4

    var id: UInt32 { rawValue }

    var shortLabel: String {
        switch self {
        case .auto: return L10n.t("quality.auto")
        case .high: return L10n.t("quality.high")
        case .locked: return L10n.t("quality.locked")
        case .balanced: return L10n.t("quality.balanced")
        case .smooth: return L10n.t("quality.smooth")
        case .low: return L10n.t("quality.low")
        }
    }

    var detailLabel: String {
        switch self {
        case .auto: return L10n.t("quality.auto.detail")
        case .high: return L10n.t("quality.high.detail")
        case .locked: return L10n.t("quality.locked.detail")
        case .balanced: return L10n.t("quality.balanced.detail")
        case .smooth: return L10n.t("quality.smooth.detail")
        case .low: return L10n.t("quality.low.detail")
        }
    }
}

struct ClientStreamQualityConfig: Sendable, Equatable {
    var mode: StreamQualityMode = .auto
    var maxLongEdge: Int = 0
    var maxFPS: Int = 0
    var maxBitrateKbps: Int = 0
    var preferHEVC: Bool = false
    var hevcUnsupported: Bool = false

    static let `default` = ClientStreamQualityConfig()
}

/// The transport supplies a ceiling, independently of the viewer's quality preset.
struct RelayStreamBudget: Equatable, Sendable {
    let maxLongEdge: Int
    let maxFPS: Int
    let maxBitrateKbps: Int
    /// What the whole link can carry. `maxBitrateKbps` is one window's share of it.
    let totalBitrateKbps: Int
    /// When `true`, this budget is a hard congestion-control constraint (e.g. RTP BWE):
    /// honor bitrate across all quality modes without prematurely shrinking resolution/FPS.
    let cc: Bool

    // Rust owns the 1.5 s / 3.5 s ramp. These are average bitrate ceilings
    // for a full-size Original stream, separate from adaptive recovery tiers.
    var isOriginalRamp: Bool {
        !cc && maxLongEdge == 2560 && maxFPS == 30 &&
            (maxBitrateKbps == 1200 || maxBitrateKbps == 2600 || maxBitrateKbps == 4900)
    }

    init?(maxLongEdge: Int, maxFPS: Int, maxBitrateKbps: Int, totalBitrateKbps: Int? = nil, cc: Bool = false) {
        guard maxLongEdge >= 2, maxFPS > 0, maxBitrateKbps > 0 else { return nil }
        self.maxLongEdge = maxLongEdge
        self.maxFPS = maxFPS
        self.maxBitrateKbps = maxBitrateKbps
        self.totalBitrateKbps = max(maxBitrateKbps, totalBitrateKbps ?? 0)
        self.cc = cc
    }
}

/// Rust can replace a connection without disconnecting its predecessor first.
/// Rotate on the callback thread, before queued MainActor work can send old media.
final class HostCaptureGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var current: UInt64 { lock.withLock { value } }

    /// Only use for the nonblocking Rust media/topology queue writes. The Rust
    /// session lock is released before on_status advances this generation.
    func sendIfCurrent(_ session: UInt64, _ send: () -> Void) {
        lock.withLock {
            if value == session { send() }
        }
    }

    @discardableResult
    func advance() -> UInt64 {
        lock.withLock {
            value &+= 1
            return value
        }
    }
}

/// A resolution change costs a new encoder, an IDR and a decoder reconfiguration.
/// Accept lower limits immediately. A sustained rise can skip intermediate sizes.
struct RelayResizePolicy {
    private(set) var pending: RelayStreamBudget?

    mutating func apply(_ budget: RelayStreamBudget?, previous: RelayStreamBudget?) -> RelayStreamBudget? {
        // An Auto budget can arrive before the viewer selects Original.
        // Do not spend the first two seconds of its ramp at the old size.
        guard let budget, !budget.isOriginalRamp, let previous, budget.maxLongEdge > previous.maxLongEdge else {
            pending = nil
            return budget
        }
        pending = budget
        return RelayStreamBudget(maxLongEdge: previous.maxLongEdge,
                                 maxFPS: budget.maxFPS, maxBitrateKbps: budget.maxBitrateKbps,
                                 totalBitrateKbps: budget.totalBitrateKbps, cc: budget.cc)
    }

    mutating func finish() -> RelayStreamBudget? {
        defer { pending = nil }
        return pending
    }
}

/// Multi-pass post-motion residual refinement state machine.
/// After rapid motion or scrolling stops for `idleRefinementDelay` (180–250 ms), re-encodes the final static frame
/// up to `maxPasses` times so VideoToolbox spends delta-frame budgets purely on high-frequency text residuals,
/// terminating early as soon as an encoded refinement delta drops below `doneBytes` (512 B).
struct IdleRefinementState: Sendable {
    static let maxPasses = 6
    static let doneBytes = 512

    private(set) var passesRemaining = 0
    private(set) var liveSequence: UInt64 = 0

    @discardableResult
    mutating func armForFreshFrame() -> UInt64 {
        liveSequence &+= 1
        passesRemaining = Self.maxPasses
        return liveSequence
    }

    mutating func reset() {
        liveSequence &+= 1
        passesRemaining = 0
    }

    mutating func takePass(for sequence: UInt64) -> Bool {
        guard sequence == liveSequence, passesRemaining > 0 else { return false }
        passesRemaining -= 1
        return true
    }

    mutating func shouldScheduleNextPass(for sequence: UInt64, encodedBytes: Int) -> Bool {
        guard sequence == liveSequence else { return false }
        if encodedBytes < Self.doneBytes {
            passesRemaining = 0
            return false
        }
        return passesRemaining > 0
    }

    static func followUpDelay(frameInterval: TimeInterval) -> TimeInterval {
        max(0.040, frameInterval)
    }
}

/// Bound recovery by a round trip plus decoder time, and pace consecutive IDRs by
/// the last IDR's wire serialization time under the active WAN budget (`bytes * 8 / budget * 2`).
struct WANKeyframePolicy {
    private var lastForced: TimeInterval?
    private var lastEncodedAt: TimeInterval?
    private var lastIDRBytes: Int = 0

    mutating func submitted(at now: TimeInterval) { lastForced = now }

    mutating func encodedIDR(bytes: Int, at now: TimeInterval) {
        lastIDRBytes = max(0, bytes)
        lastEncodedAt = now
    }

    private var lastAnchor: TimeInterval? {
        switch (lastForced, lastEncodedAt) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
    }

    /// Remaining estimated wire serialization time for the last IDR (`bytes * 8 / budgetBps`).
    func inFlightRemaining(at now: TimeInterval, budgetBps: Int) -> TimeInterval {
        guard lastIDRBytes > 0, budgetBps > 0, let anchor = lastAnchor else { return 0 }
        let wireTx = min(2.5, Double(lastIDRBytes * 8) / Double(max(100_000, budgetBps)))
        return max(0, anchor + wireTx - now)
    }

    func wait(at now: TimeInterval, rttMs: UInt32, budgetBps: Int = 0) -> TimeInterval {
        guard let anchor = lastAnchor else { return 0 }
        let baseInterval = min(0.9, max(0.4, 0.2 + Double(rttMs) / 1000))
        let bwInterval: TimeInterval = (lastIDRBytes > 0 && budgetBps > 0)
            ? min(5.0, Double(lastIDRBytes * 8 * 2) / Double(max(100_000, budgetBps)))
            : 0
        let interval = max(baseInterval, bwInterval)
        return max(0, anchor + interval - now)
    }
}

/// Keep all relay thresholds together so a change in any limit triggers a live update.
struct RelayRTTProfile: Equatable, Sendable {
    private let thresholdMs: UInt32
    let maxLongEdge: Int
    let maxFPS: Int
    let maxAutoBitrate: Int

    private static let profiles = [
        Self(thresholdMs: 260, maxLongEdge: 1280, maxFPS: 18, maxAutoBitrate: 1_200_000),
        Self(thresholdMs: 250, maxLongEdge: 1600, maxFPS: 18, maxAutoBitrate: 2_500_000),
        Self(thresholdMs: 180, maxLongEdge: 1600, maxFPS: 22, maxAutoBitrate: 2_500_000),
        Self(thresholdMs: 160, maxLongEdge: 1600, maxFPS: 22, maxAutoBitrate: 5_000_000),
        Self(thresholdMs: 120, maxLongEdge: 1920, maxFPS: 26, maxAutoBitrate: 5_000_000),
        Self(thresholdMs: 110, maxLongEdge: 1920, maxFPS: 26, maxAutoBitrate: 9_500_000)
    ]
    private static let healthy = Self(thresholdMs: 0, maxLongEdge: 1920, maxFPS: 30, maxAutoBitrate: 9_500_000)

    static func resolve(_ rttMs: UInt32, previous: Self? = nil) -> Self {
        // Back off immediately, but require a 12 ms margin before raising quality.
        // Small RTT oscillations near a resize boundary otherwise force repeated IDRs.
        profiles.first { profile in
            let wasAbove = (previous?.thresholdMs ?? 0) >= profile.thresholdMs
            return rttMs >= profile.thresholdMs - (wasAbove ? 12 : 0)
        } ?? healthy
    }
}

/// The host observes its own RTT independently of the Android auto preset.
/// Only relax a limit once RTT has moved clearly below its entry threshold.
enum DirectRTTProfile: UInt32, CaseIterable, Sendable {
    case fast = 0, medium = 65, reducedFPS = 95, slow = 140, reducedBitrate = 160

    static func resolve(_ ms: UInt32, previous: Self? = nil) -> Self {
        for band in allCases.reversed() where band != .fast {
            let margin: UInt32 = (previous?.rawValue ?? 0) >= band.rawValue ? 12 : 0
            if ms >= band.rawValue - margin { return band }
        }
        return .fast
    }

    var maxLongEdge: Int {
        switch self {
        case .fast: 2560
        case .medium, .reducedFPS: 1600
        case .slow, .reducedBitrate: 1280
        }
    }

    var maxFPS: Int {
        switch self {
        case .fast: 60
        case .medium: 45
        case .reducedFPS, .slow, .reducedBitrate: 30
        }
    }
}

/// Decides when High quality may leave the 2560 px cap on a direct link. Every size change
/// costs an IDR, so 20 Mbps has to hold for 5 s first, and only a drop below 15 Mbps goes back.
/// Feed it the budget of the whole link: a menu or a second window shrinks the shares, not the link.
struct NativeDetailGate: Sendable {
    static let holdSeconds: TimeInterval = 5
    private var open = false
    private var fastSince: TimeInterval?

    func isOpen(at now: TimeInterval) -> Bool {
        open || fastSince.map { now - $0 >= Self.holdSeconds } ?? false
    }

    /// Time left until the gate opens if the budget stays where it is.
    func remaining(at now: TimeInterval) -> TimeInterval? {
        guard !isOpen(at: now), let fastSince else { return nil }
        return Self.holdSeconds - (now - fastSince)
    }

    mutating func update(kbps: Int, now: TimeInterval) {
        open = isOpen(at: now) && kbps >= 15_000
        fastSince = kbps >= 20_000 ? (fastSince ?? now) : nil
    }
}

/// One timer drives both congestion recovery and relay startup. New pressure
/// supersedes the pending step, including the last step of a running ramp.
struct CaptureRateControl: Sendable {
    enum Ramp: Int, Sendable {
        case initial = 2_000_000
        case intermediate = 5_000_000
    }

    private let isRelay: Bool
    private(set) var level = 0
    private(set) var ramp: Ramp?

    init(isRelay: Bool) {
        self.isRelay = isRelay
        ramp = isRelay ? .initial : nil
    }

    var nextDelayMs: Int? {
        if level > 0 { return isRelay ? 10_000 : 8_000 }
        switch ramp {
        case .initial: return 1_500
        case .intermediate: return 2_000
        case nil: return nil
        }
    }

    mutating func recordCongestion() {
        level = min(level + 1, isRelay ? 3 : 2)
        if ramp != nil { ramp = .initial }
    }

    mutating func advance() {
        if level > 0 {
            level -= 1
        } else {
            ramp = ramp == .initial ? .intermediate : nil
        }
    }
}

/// Captures a single macOS window via ScreenCaptureKit and hardware-encodes frames via VideoToolbox (H.264 / HEVC Annex-B).
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct SendableSampleBuffer: @unchecked Sendable {
        let value: CMSampleBuffer
    }
    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var encoderCache: [String: VTCompressionSession] = [:]
    private var activeEncoderWidth: Int32 = 0
    private var activeEncoderHeight: Int32 = 0
    private let captureQueue = DispatchQueue(label: "ren.onekb.openuu.capture", qos: .userInteractive)
    private var targetWindowID: UInt32 = 0
    /// Always reports the 2x Retina logical-equivalent dimensions in packet headers so the Client window
    /// never resizes or shifts mouse coordinates when internal capture resolution scales down during video motion.
    private var encodedWidth: UInt16 = 0
    private var encodedHeight: UInt16 = 0
    private var forceNextKeyframe = true
    private var currentFilter: SCContentFilter?
    private var currentConfig: SCStreamConfiguration?
    private var desktopDisplayID: CGDirectDisplayID?
    private var desktopExcludeInputHUDs: Bool = true
    private var lastEncodedWallTime: CFAbsoluteTime = 0
    private var updatingConfig = false
    private var configDirty = false
    private var wanStatsStart: TimeInterval = 0
    private var wanStatsBytes = 0
    private var wanStatsFrames = 0
    private var wanStatsIDRs = 0
    private var currentFPS: Int = 60
    private var lastTrackedSize: CGSize = .zero
    private(set) var isFloatingPopover: Bool = false
    private var mobilePaused = false
    private var desktopActivityState: WindowStreamActivityState = .active
    private var bitrateShare: WindowBitrateShare?
    private var usesBackgroundBitrate: Bool {
        desktopActivityState == .background || (activeTransportBudget != nil && bitrateShare?.priority == false)
    }
    private var streamPaused: Bool { mobilePaused || desktopActivityState == .paused }
    private var isNativeMenuPopover: Bool = false
    private var hasDetectedAlphaTrim: Bool = false
    var captureScaleFactor: CGFloat = 2.0
    var dynamicResolutionEnabled: Bool = true
    var networkTier: StreamNetworkTier = .lan {
        didSet {
            if oldValue != networkTier {
                relayBudget = nil
                directRTT = nil
            }
        }
    }
    var linkRTTMs: UInt32 = 0
    var clientQuality: ClientStreamQualityConfig = .default
    var relayBudget: RelayStreamBudget? {
        didSet {
            if relayBudget?.cc != true {
                ccBelowFloorSince = nil
                lockedCCEdgeCap = nil
                nativeDetail = NativeDetailGate()
            } else if let budget = relayBudget {
                nativeDetail.update(kbps: budget.totalBitrateKbps, now: ProcessInfo.processInfo.systemUptime)
                lockedCCEdgeCap = Self.resolveLockedCCEdgeCap(
                    kbps: budget.maxBitrateKbps,
                    previous: lockedCCEdgeCap
                )
            }
        }
    }
    /// Hysteresis-guarded long-edge ceiling for `.locked` on WAN Direct CC links.
    private var lockedCCEdgeCap: Int?
    var nativeDetail = NativeDetailGate()
    private(set) var pendingNativeDetail: DispatchWorkItem?
    /// Set once this Mac could not encode the native size in hardware. Holds until the engine is replaced.
    private var nativeSizeFailed = false
    private var usesNativeSize: Bool {
        guard !nativeSizeFailed else { return false }
        return switch networkTier {
        case .lan: true
        case .wanDirect: nativeDetail.isOpen(at: ProcessInfo.processInfo.systemUptime)
        case .wanRelay: false
        }
    }
    private var highQualityFallbackEdge: Int { networkTier == .lan ? 3200 : 2560 }

    private func canLeaveNativeSize(longEdge: Int) -> Bool {
        !nativeSizeFailed && (clientQuality.mode == .high || autoDirectBudget != nil) && dynamicResolutionEnabled && !isFloatingPopover
            && longEdge > highQualityFallbackEdge
    }

    /// Call when an encoder of this size does not work. True means a smaller size is worth another try.
    func leaveNativeSize(longEdge: Int) -> Bool {
        guard canLeaveNativeSize(longEdge: longEdge) else { return false }
        nativeSizeFailed = true
        OpenUULogger.shared.warn("CAPTURE", "native size \(longEdge)px not encodable, staying at \(highQualityFallbackEdge)px")
        return true
    }
    /// When a `cc` budget first fell below `ccResolutionDegradeFloorKbps` (1.5 Mbps). Written
    /// only by `refreshCCFloorState()`; dimension getters read it without side effects.
    private var ccBelowFloorSince: TimeInterval?
    private var pendingCCFloorCheck: DispatchWorkItem?
    // Direct paths can have a temporary startup or congestion budget.
    private var activeTransportBudget: RelayStreamBudget? { networkTier == .lan ? nil : relayBudget }
    private var autoDirectBudget: RelayStreamBudget? {
        guard networkTier == .wanDirect, clientQuality.mode == .auto, !isFloatingPopover,
              let budget = relayBudget, budget.cc else { return nil }
        return budget
    }

    /// Hysteresis-guarded long-edge ceiling for `.locked` quality on `wanDirect` CC links:
    /// step down immediately at `<= 1500` (1920) / `<= 4000` (2560), and require a wider margin
    /// (`>= 3000` / `>= 6000`) to step back up so BWE oscillation cannot trigger resize IDRs.
    static func resolveLockedCCEdgeCap(kbps: Int, previous: Int?) -> Int {
        if kbps <= 1_500 { return 1920 }
        if previous == 1920 && kbps < 3_000 { return 1920 }
        if kbps <= 4_000 { return 2560 }
        if previous == 2560 && kbps < 6_000 { return 2560 }
        return 3840
    }

    /// Manual presets retain their size until severe congestion persists for 3 s.
    private static let ccResolutionDegradeFloorKbps = 1_500

    private func ccAllowsDegrade(_ budget: RelayStreamBudget) -> Bool {
        guard budget.cc else { return true }
        guard let since = ccBelowFloorSince else { return false }
        return CFAbsoluteTimeGetCurrent() - since >= 3.0
    }

    /// Single writer of `ccBelowFloorSince`. Runs on `captureQueue` before parameters are
    /// recomputed. Triggers only when a `cc == true` budget stays below 1.5 Mbps for 3 s.
    private func refreshCCFloorState() {
        guard let budget = activeTransportBudget, budget.cc else {
            ccBelowFloorSince = nil
            pendingCCFloorCheck?.cancel()
            pendingCCFloorCheck = nil
            return
        }
        guard budget.maxBitrateKbps < Self.ccResolutionDegradeFloorKbps else {
            ccBelowFloorSince = nil
            pendingCCFloorCheck?.cancel()
            pendingCCFloorCheck = nil
            return
        }
        guard ccBelowFloorSince == nil else { return }
        ccBelowFloorSince = CFAbsoluteTimeGetCurrent()
        // No further event may arrive while the budget stays low; re-evaluate after 3 s.
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingCCFloorCheck = nil
            self.reconcileLiveStreamParameters()
        }
        pendingCCFloorCheck?.cancel()
        pendingCCFloorCheck = check
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(3_050), execute: check)
    }

    /// The budget is only sent when it changes, so a steady link needs a timer to open the gate.
    private func scheduleNativeDetailCheck() {
        pendingNativeDetail?.cancel()
        pendingNativeDetail = nil
        guard networkTier == .wanDirect, clientQuality.mode == .high, !isFloatingPopover,
              let delay = nativeDetail.remaining(at: ProcessInfo.processInfo.systemUptime) else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingNativeDetail = nil
            self.reconcileLiveStreamParameters(allowDirectUpgrade: true)
        }
        pendingNativeDetail = check
        captureQueue.asyncAfter(deadline: .now() + delay + 0.05, execute: check)
    }

    private var directRTT: DirectRTTProfile?
    private var directProfile: DirectRTTProfile { directRTT ?? .resolve(linkRTTMs) }
    private var pendingDirectResize: DispatchWorkItem?
    private var relayProfile = RelayRTTProfile.resolve(0)
    var rateControl = CaptureRateControl(isRelay: false)
    private var congestionLevel: Int { rateControl.level }
    private var rateUpdate: DispatchWorkItem?
    private var relayResize = RelayResizePolicy()
    private var pendingResize: DispatchWorkItem?
    private var keyframePolicy = WANKeyframePolicy()
    private var pendingKeyframe: DispatchWorkItem?
    private var encoderGeneration: UInt64 = 0
    private var activeEncoderRequestedHEVC: Bool = false
    private var prefersHEVC: Bool {
        !clientQuality.hevcUnsupported && !isFloatingPopover && (
            networkTier.prefersHEVC || clientQuality.preferHEVC ||
            clientQuality.mode == .smooth || clientQuality.mode == .low
        )
    }
    private var pixelCropRect: (x: Int, y: Int, w: Int, h: Int)?
    private var cropPool: CVPixelBufferPool?
    private var cropSize = CGSize.zero
    private var lastEncodedPixelBuffer: CVPixelBuffer?
    private var lastEncodedPTS: CMTime = .invalid
    private var encodedFrameCount: UInt64 = 0
    private var resizeDropBudget: Int = 0
    private var expectedCaptureWidth: Int = 0
    private var expectedCaptureHeight: Int = 0
    private var idleRefineWorkItem: DispatchWorkItem?
    private var idleRefinement = IdleRefinementState()
    /// 直连时的保底出帧定时器：一个帧间隔内没编过帧，就重编最后一帧。
    private var idleCadenceWorkItem: DispatchWorkItem?
    // Phase 0 latency instrumentation: map CMTime PTS (microseconds) -> capture Unix epoch microseconds.
    private let captureTimestampLock = NSLock()
    private var captureEpochByPTSUS: [Int64: UInt64] = [:]
    private var capturePTSOrder: [Int64] = []
    private var lastMonotonicEpochUS: UInt64 = 0
    private var latencyWindowStart: TimeInterval = 0
    private var encodeLatencySamplesMs: [Double] = []

    private func nextMonotonicEpochUS() -> UInt64 {
        let raw = UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000.0))
        captureTimestampLock.lock()
        let mono = max(raw, lastMonotonicEpochUS &+ 1)
        lastMonotonicEpochUS = mono
        captureTimestampLock.unlock()
        return mono
    }

    private static func ptsKeyUS(_ pts: CMTime) -> Int64 {
        guard pts.isValid, pts.timescale > 0 else { return -1 }
        return CMTimeConvertScale(pts, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
    }

    private func recordCaptureTimestamp(for pts: CMTime, epochUS: UInt64) {
        let key = Self.ptsKeyUS(pts)
        captureTimestampLock.lock()
        if captureEpochByPTSUS[key] == nil {
            capturePTSOrder.append(key)
        }
        captureEpochByPTSUS[key] = epochUS
        while capturePTSOrder.count > 48 {
            let oldest = capturePTSOrder.removeFirst()
            captureEpochByPTSUS.removeValue(forKey: oldest)
        }
        captureTimestampLock.unlock()
    }

    private func consumeCaptureTimestamp(for pts: CMTime) -> UInt64? {
        let key = Self.ptsKeyUS(pts)
        captureTimestampLock.lock()
        let val = captureEpochByPTSUS.removeValue(forKey: key)
        if val != nil, let idx = capturePTSOrder.firstIndex(of: key) {
            capturePTSOrder.remove(at: idx)
        }
        captureTimestampLock.unlock()
        return val
    }

    private static func percentileMs(_ sorted: [Double], pct: Int) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = (sorted.count - 1) * pct / 100
        return sorted[idx]
    }

    /// 发送队列积压时返回 true，这时先不编码。
    var isEncodePaused: ((UInt32) -> Bool)?
    private var pausedEncodeRetry: DispatchWorkItem?
    var onEncodedFrame: ((_ codec: UInt8, _ flags: UInt8, _ windowID: UInt32, _ ptsUS: UInt64, _ width: UInt16, _ height: UInt16, _ data: Data) -> Void)?
    var onContentInsetDetected: ((_ windowID: UInt32, _ insetOrigin: CGPoint, _ croppedLogicalSize: CGSize) -> Void)?
    var onStreamStopped: ((_ windowID: UInt32, _ errorDescription: String) -> Void)?

    /// Ensures small floating popovers/context menus meet hardware H.264/HEVC encoder & decoder minimum dimensions.
    private func normalizedEncodeDimensions(width: Int, height: Int, isPopover: Bool) -> (w: Int, h: Int) {
        var w = max(2, width & ~1)
        var h = max(2, height & ~1)
        if isPopover && (w < 128 || h < 128) {
            let scale = max(128.0 / CGFloat(w), 128.0 / CGFloat(h))
            w = max(128, Int(ceil(CGFloat(w) * scale)) & ~1)
            h = max(128, Int(ceil(CGFloat(h) * scale)) & ~1)
        }
        if clientQuality.mode != .locked, let budget = activeTransportBudget, ccAllowsDegrade(budget) {
            let cap = budget.cc
                ? min(budget.maxLongEdge, budget.maxBitrateKbps < 1_200 ? 1280 : 1600)
                : budget.maxLongEdge
            if max(w, h) > cap {
                let scale = CGFloat(cap) / CGFloat(max(w, h))
                let minimum = isPopover ? min(128, cap & ~1) : 2
                w = max(minimum, Int((CGFloat(w) * scale).rounded()) & ~1)
                h = max(minimum, Int((CGFloat(h) * scale).rounded()) & ~1)
            }
        }
        return (w, h)
    }

    /// Computes steady, non-oscillating pixel dimensions for capture & H.264/HEVC encoding.
    /// Preserves native 2x Retina / 1x physical backing resolution up to clean tier & client-quality budgets.
    func effectiveEncodeDimensions(for logicalSize: CGSize) -> (w: Int, h: Int) {
        let baseScale = max(1.0, captureScaleFactor)
        let nativeW = max(2.0, logicalSize.width * baseScale)
        let nativeH = max(2.0, logicalSize.height * baseScale)

        let rawW: Int
        let rawH: Int
        if isFloatingPopover {
            rawW = max(2, Int(nativeW.rounded()) & ~1)
            rawH = max(2, Int(nativeH.rounded()) & ~1)
        } else {
            var targetMaxPx: CGFloat
            if dynamicResolutionEnabled {
                switch networkTier {
                case .lan:
                    targetMaxPx = 3200.0
                case .wanDirect:
                    let congestionCap = congestionLevel >= 2 ? 1280 : (congestionLevel == 1 ? 1600 : 2560)
                    targetMaxPx = CGFloat(min(directProfile.maxLongEdge, congestionCap))
                case .wanRelay:
                    let congestionCap = congestionLevel >= 2 ? 1280 : (congestionLevel == 1 ? 1600 : 1920)
                    targetMaxPx = CGFloat(activeTransportBudget?.maxLongEdge ?? min(relayProfile.maxLongEdge, congestionCap))
                }
            } else {
                targetMaxPx = switch networkTier {
                case .wanRelay: 2560.0
                case .lan, .wanDirect: 3840.0
                }
            }

            switch clientQuality.mode {
            case .auto:
                if dynamicResolutionEnabled, let budget = autoDirectBudget {
                    let ceiling = directProfile == .fast && !nativeSizeFailed ? 3840 : directProfile.maxLongEdge
                    targetMaxPx = CGFloat(min(ceiling, budget.maxLongEdge))
                }
                if congestionLevel >= 2 {
                    targetMaxPx = min(targetMaxPx, 1280.0)
                } else if congestionLevel == 1 {
                    targetMaxPx = min(targetMaxPx, 1600.0)
                }
            case .high:
                targetMaxPx = max(targetMaxPx, usesNativeSize ? 3840.0 : CGFloat(highQualityFallbackEdge))
            case .locked:
                // Allow up to 4K native pixels (3840) on LAN and high-bandwidth direct links,
                // but cap long edge with hysteresis under tight WAN CC budgets so a 4K Retina
                // IDR (~117 KB) cannot saturate a 1–3 Mbps uplink or oscillate encoder sizes.
                if networkTier == .wanDirect, let budget = activeTransportBudget, budget.cc {
                    let cap = lockedCCEdgeCap ?? Self.resolveLockedCCEdgeCap(kbps: budget.maxBitrateKbps, previous: nil)
                    targetMaxPx = CGFloat(cap)
                } else {
                    targetMaxPx = 3840.0
                }
            case .balanced:
                targetMaxPx = min(targetMaxPx, 1920.0)
            case .smooth:
                targetMaxPx = min(targetMaxPx, 1280.0)
            case .low:
                targetMaxPx = min(targetMaxPx, 960.0)
            }

            if clientQuality.maxLongEdge > 0 {
                let minimum = clientQuality.mode == .locked || usesOriginalRelayRamp ? 2 : (activeTransportBudget == nil ? 640 : 480)
                targetMaxPx = min(targetMaxPx, CGFloat(max(minimum, clientQuality.maxLongEdge)))
            }

            let maxNativeEdge = max(1.0, max(nativeW, nativeH))
            if maxNativeEdge > targetMaxPx {
                let scale = targetMaxPx / maxNativeEdge
                rawW = max(2, Int((nativeW * scale).rounded()) & ~1)
                rawH = max(2, Int((nativeH * scale).rounded()) & ~1)
            } else {
                rawW = max(2, Int(nativeW.rounded()) & ~1)
                rawH = max(2, Int(nativeH.rounded()) & ~1)
            }
        }
        return normalizedEncodeDimensions(width: rawW, height: rawH, isPopover: isFloatingPopover)
    }

    private var usesOriginalRelayRamp: Bool {
        networkTier == .wanRelay && clientQuality.mode == .high && !isFloatingPopover &&
            (activeTransportBudget?.isOriginalRamp ?? true)
    }

    // Preserve the 0.10.3 cadence. RTT only affects frame rate on this ramp.
    private static func originalRelayFPS(_ rttMs: UInt32) -> Int {
        rttMs >= 250 ? 18 : rttMs >= 160 ? 20 : 24
    }

    /// Original quality can spend the full transport allowance. During a probe
    /// the encoder may still be at 480 px while the bitrate is already rising.
    private var originalRelayBitrate: Int? {
        guard networkTier == .wanRelay, clientQuality.mode == .high || clientQuality.mode == .locked,
              !isFloatingPopover, let budget = activeTransportBudget else { return nil }
        let clientCap = clientQuality.maxBitrateKbps > 0 ? clientQuality.maxBitrateKbps : 9_500
        return min(9_500, budget.maxBitrateKbps, clientCap) * 1_000
    }

    private var directDetail: Bool {
        networkTier == .wanDirect && (clientQuality.mode == .high || clientQuality.mode == .locked) && !isFloatingPopover
    }

    private var coalesceKeyframes: Bool {
        networkTier == .wanRelay || (networkTier == .wanDirect && !isFloatingPopover)
    }

    func effectiveTargetFPS(baseFPS: Int, encodedPixels: Int) -> Int {
        var normal = normalTargetFPS(baseFPS: baseFPS, encodedPixels: encodedPixels)
        // Apply the floor after both the transport and pixel-detail caps.
        if networkTier == .wanDirect, let budget = activeTransportBudget, !budget.cc {
            normal = min(baseFPS, max(20, normal))
            if clientQuality.maxFPS > 0 { normal = min(normal, clientQuality.maxFPS) }
        }
        guard desktopActivityState == .background else { return normal }
        // A second display is usually still being watched, so it keeps enough frames to follow.
        return min(normal, desktopDisplayID == nil ? 5 : 15)
    }

    private func normalTargetFPS(baseFPS: Int, encodedPixels: Int) -> Int {
        var tierCap: Int
        switch networkTier {
        case .lan:
            tierCap = max(20, min(60, baseFPS))
        case .wanDirect:
            let cap = congestionLevel >= 1 ? 30 : directProfile.maxFPS
            tierCap = max(20, min(cap, baseFPS))
        case .wanRelay:
            let congestionCap = congestionLevel >= 2 ? 18 : (congestionLevel == 1 ? 22 : 30)
            tierCap = min(activeTransportBudget?.maxFPS ?? min(relayProfile.maxFPS, congestionCap), max(15, baseFPS))
        }

        switch clientQuality.mode {
        case .auto:
            if let budget = autoDirectBudget { tierCap = min(tierCap, budget.maxFPS) }
            if congestionLevel >= 2 {
                tierCap = min(tierCap, 24)
            }
        case .high, .locked:
            tierCap = min(tierCap, 60)
        case .balanced:
            tierCap = min(tierCap, 45)
        case .smooth:
            tierCap = min(tierCap, 30)
        case .low:
            tierCap = min(tierCap, 24)
        }

        if clientQuality.mode == .locked {
            if clientQuality.maxFPS > 0 { tierCap = min(tierCap, clientQuality.maxFPS) }
            if let budget = activeTransportBudget, !budget.cc { tierCap = min(tierCap, budget.maxFPS) }
            if !isFloatingPopover && networkTier != .lan && encodedPixels > 0 {
                // Estimate the cadence from the available bits per frame, never
                // feeding the reduced cadence back into the bitrate calculation.
                if let budget = activeTransportBudget, budget.cc {
                    // Under cc=true direct budgets, allow locked quality to trade down FPS to preserve
                    // native-resolution detail, but keep a 20 fps floor to avoid 8-12 fps stalls.
                    let clientCap = clientQuality.maxBitrateKbps > 0 ? clientQuality.maxBitrateKbps * 1_000 : Int.max
                    let availBps = min(budget.maxBitrateKbps * 1_000, clientCap)
                    let detailFPS = Int(Double(availBps) / (Double(encodedPixels) * 0.08))
                    tierCap = min(tierCap, max(20, detailFPS))
                } else {
                    let bps = targetBitrate(pixels: encodedPixels, fps: tierCap)
                    let detailFPS = Int(Double(bps) / (Double(encodedPixels) * 0.08))
                    tierCap = min(tierCap, detailFPS)
                }
            }
            return max(1, tierCap)
        }
        if usesOriginalRelayRamp {
            let cap = congestionLevel >= 2 ? 18 : (congestionLevel == 1 ? 20 : 24)
            if clientQuality.maxFPS > 0 { tierCap = min(tierCap, clientQuality.maxFPS) }
            return min(tierCap, cap, Self.originalRelayFPS(linkRTTMs))
        }
        if clientQuality.maxFPS > 0 {
            tierCap = min(tierCap, max(activeTransportBudget == nil ? 15 : 6, clientQuality.maxFPS))
        }
        if let budget = activeTransportBudget {
            if directDetail && encodedPixels >= 960 * 540 && !budget.cc {
                // Preserve the negotiated pixel count on non-CC paths. At HD resolutions
                // reduce cadence first, without reducing the bitrate again.
                let clientCap = clientQuality.maxBitrateKbps
                let kbps = min(budget.maxBitrateKbps, clientCap > 0 ? clientCap : budget.maxBitrateKbps)
                if kbps < 6_900 {
                    let fps = Int((Double(kbps) * 1_000 / (Double(encodedPixels) * 0.09)).rounded())
                    tierCap = min(tierCap, max(8, fps))
                }
            }
            if let bps = originalRelayBitrate, budget.maxLongEdge > 960, encodedPixels > 960 * 540 {
                // Keep the full cadence at 1440p and on smaller windows.
                let largeDesktop = encodedPixels > 1600 * 900
                if bps >= 6_900_000 || (!largeDesktop && bps == 3_500_000 && budget.maxFPS == 24) {
                    return budget.cc ? tierCap : min(tierCap, budget.maxFPS)
                }
                // Spend more bits per frame on text over moving video. Keep
                // small windows and bitrate probes at the old size responsive.
                if budget.maxLongEdge == 1280 && budget.maxBitrateKbps == 750 {
                    tierCap = min(tierCap, 10)
                } else if largeDesktop && (3_500_000...4_300_000).contains(bps) {
                    // Keep the 18 fps desktop cadence across both tiers so
                    // a bitrate increase goes toward sharper text.
                    tierCap = min(tierCap, 18)
                } else if budget.maxLongEdge >= 1280 && bps < 3_500_000 {
                    // A 1080p desktop has 2.25x as many pixels as 720p.
                    // Let the same budget fund fewer frames while the relay
                    // measures capacity, including when the client caps bps.
                    let detailFPS = Int((Double(bps) / (Double(encodedPixels) * 0.105)).rounded())
                    let floorFPS = encodedPixels > 1280 * 720 ? 6 : 12
                    tierCap = min(tierCap, max(floorFPS, min(18, detailFPS)))
                } else {
                    let detailFPS = Int((Double(bps) / (Double(encodedPixels) * 0.09)).rounded())
                    // Avoid slowing down small windows on a rate increase.
                    let floorFPS = bps >= 4_300_000 ? 24 : 15
                    tierCap = min(tierCap, max(floorFPS, budget.maxFPS * 3 / 4, detailFPS))
                }
            }
            return budget.cc ? tierCap : min(tierCap, budget.maxFPS)
        }
        return max(15, tierCap)
    }

    func idleRefinementDelay(frameInterval: TimeInterval) -> TimeInterval? {
        guard congestionLevel == 0 else { return nil }
        guard desktopActivityState == .active, !mobilePaused, !isFloatingPopover else { return nil }
        if clientQuality.mode == .high, let bps = originalRelayBitrate, bps >= 1_100_000 {
            // At 6 fps the next capture is already 167 ms away. Allow for
            // scheduling jitter so a moving desktop does not get duplicate frames.
            return max(0.180, frameInterval * 1.5)
        }
        guard (activeTransportBudget?.maxFPS ?? 60) > 10,
              clientQuality.mode != .locked || frameInterval < 0.1 else { return nil }
        return 0.180
    }

    /// 直连时静止画面的出帧间隔，最高 30fps。画面不动也持续出 P 帧：编码器逐帧补残差，
    /// 文字自然变清晰；接收端也能在一帧之内发现丢包，不用等到下一次画面变化。
    /// 中继带宽紧，局域网用不着，后台窗口和弹出菜单也不需要，这些情况返回 nil。
    func idleCadenceInterval(frameInterval: TimeInterval) -> TimeInterval? {
        guard networkTier == .wanDirect else { return nil }
        guard desktopActivityState == .active, !mobilePaused, !isFloatingPopover else { return nil }
        return max(1.0 / 30.0, frameInterval)
    }

    func startCapture(
        window: SCWindow,
        fps: Int = 60,
        scaleFactor: CGFloat = 2.0,
        treatAsFloatingPopover: Bool? = nil
    ) async throws {
        await stopCapture()
        // Build filter first so we can read the window's true backing `pointPixelScale` (1.0 on 1x Mac mini
        // external monitors, 2.0 on Retina displays) instead of assuming 2.0 and mismatching buffer dimensions!
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let filterScale = CGFloat(max(1.0, filter.pointPixelScale))

        self.targetWindowID = window.windowID
        self.currentFPS = fps
        self.isFloatingPopover = treatAsFloatingPopover ?? (window.windowLayer > 0)
        // Native macOS context/popup menus (`NSMenu`, `kCGPopUpMenuWindowLevel` == 101) use `NSVisualEffectView`
        // (`CABackdropLayer`) without custom outer transparent shadow margins. Capturing them with
        // `shouldBeOpaque = true` ensures ScreenCaptureKit renders an opaque system menu material in both
        // Light Mode and Dark Mode instead of leaving the backdrop transparent black!
        self.isNativeMenuPopover = self.isFloatingPopover && (window.windowLayer >= 100)
        self.hasDetectedAlphaTrim = isNativeMenuPopover
        self.pixelCropRect = nil
        self.cropPool = nil
        self.lastEncodedPixelBuffer = nil
        self.lastEncodedPTS = .invalid
        self.encodedFrameCount = 0
        self.resizeDropBudget = 0
        self.captureScaleFactor = min(scaleFactor, max(1.0, filterScale))
        self.lastTrackedSize = window.frame.size

        // Wire headers always carry 2x Retina-equivalent logical dimensions so Clients compute `logical = header / 2`.
        let reportedW = max(2, Int(window.frame.width * 2.0) & ~1)
        let reportedH = max(2, Int(window.frame.height * 2.0) & ~1)
        self.encodedWidth = UInt16(reportedW)
        self.encodedHeight = UInt16(reportedH)
        self.forceNextKeyframe = true

        resetRateControl()
        let (encW, encH) = try activateStartEncoder(for: window.frame.size, fps: fps)

        let effFPS = effectiveTargetFPS(baseFPS: fps, encodedPixels: encW * encH)
        let useBGRA = isFloatingPopover && !isNativeMenuPopover
        let config = SCStreamConfiguration()
        config.width = encW
        config.height = encH
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effFPS))
        // For custom floating popovers (`0 < windowLayer < 100`, e.g. WeChat emoji picker), use BGRA so we can
        // auto-trim transparent custom shadow margins! For native menus (`>= 100`) and normal windows, use `420f`.
        config.pixelFormat = useBGRA
            ? kCVPixelFormatType_32BGRA
            : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        Self.applyCanonicalSRGBStreamConfig(config, isBGRA: useBGRA)
        config.showsCursor = false
        config.queueDepth = 3
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            // Always force `.best` so ScreenCaptureKit samples from the crisp 2x Retina backing store instead of
            // dropping to 1x nominal resolution!
            config.captureResolution = .best
            config.ignoreShadowsDisplay = true
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipDisplay = true
            config.ignoreGlobalClipSingleWindow = true
            // Keep opaque backing for normal windows and native `NSMenu` context menus; keep transparent
            // only for custom app popovers (`0 < windowLayer < 100`) until shadow-trim check completes.
            config.shouldBeOpaque = !useBGRA
            config.presenterOverlayPrivacyAlertSetting = .never
        }
        if #available(macOS 14.2, *) {
            // Each child window / Mini Program / floating popover is captured as its own independent stream by
            // `MultiWindowCaptureManager`, so never composite child windows into the parent window's backing frame.
            config.includeChildWindows = false
        }

        self.currentFilter = filter
        self.currentConfig = config

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        captureQueue.sync {
            self.stream = scStream
        }
        do {
            try await scStream.startCapture()
        } catch {
            captureQueue.sync {
                if self.stream === scStream {
                    self.stream = nil
                }
            }
            throw error
        }

        scheduleInitialScreenshotFallbacks(scStream: scStream, filter: filter, config: config)
    }

    private func scheduleInitialScreenshotFallbacks(
        scStream: SCStream,
        filter: SCContentFilter,
        config: SCStreamConfiguration
    ) {
        // Guarantee an immediate IDR keyframe even when a newly opened window is completely static
        // (e.g. WeChat Image Viewer showing a still photo) or resides on another macOS Space where
        // SCStream may not push an initial damage frame until interacted with. Retry at 450ms in case
        // the window backing store was still initializing at 140ms.
        Task { [weak self] in
            for delayMs in [140, 450, 900] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self else { return }
                let needsInitialFallback: Bool = self.captureQueue.sync {
                    self.stream === scStream && self.encodedFrameCount == 0
                }
                guard needsInitialFallback else { return }
                if let shotBuffer = try? await SCScreenshotManager.captureSampleBuffer(
                    contentFilter: filter,
                    configuration: config
                ) {
                    let wrapped = SendableSampleBuffer(value: shotBuffer)
                    self.captureQueue.async { [weak self] in
                        guard let self, self.stream === scStream, self.encodedFrameCount == 0 else { return }
                        self.forceNextKeyframe = true
                        self.encodeCapturedSampleBuffer(wrapped.value, ignoreIdleStatus: true)
                    }
                }
            }
        }
    }

    static func wallpaperPreview(_ url: URL) async -> Data? {
        guard !Task.isCancelled, url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480
              ] as CFDictionary) else { return nil }
        return previewJPEG(image)
    }

    static func displayPreview(_ id: CGDirectDisplayID) async -> Data? {
        guard !Task.isCancelled, !ScreenLockMonitor.querySessionLocked(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == id }),
              display.width > 0, display.height > 0, !Task.isCancelled else { return nil }
        let excluded = buildDesktopExcludedWindows(excludeInputHUDs: true, content: content)
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let config = SCStreamConfiguration()
        let edge = max(display.width, display.height)
        config.width = max(1, display.width * 480 / edge)
        config.height = max(1, display.height * 480 / edge)
        config.showsCursor = false
        config.scalesToFit = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled, !ScreenLockMonitor.querySessionLocked() else { return nil }
        return previewJPEG(image)
    }

    static func previewJPEG(_ image: CGImage) -> Data? {
        let bitmap = NSBitmapImageRep(cgImage: image)
        for quality in [0.68, 0.4] {
            if let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               jpeg.count <= 32 * 1024 { return jpeg }
        }
        return nil
    }

    /// Builds the list of windows to exclude from Full Remote Desktop capture:
    /// optional macOS input HUDs plus any active OpenUU privacy black-screen overlays.
    private static func buildDesktopExcludedWindows(
        excludeInputHUDs: Bool,
        content: SCShareableContent
    ) -> [SCWindow] {
        let privacyOverlayIDs = PrivacyScreenManager.currentOverlayWindowIDs()
        return content.windows.filter { win in
            if privacyOverlayIDs.contains(win.windowID) {
                return true
            }
            guard excludeInputHUDs else { return false }
            let bid = (win.owningApplication?.bundleIdentifier ?? "").lowercased()
            return bid.contains("cursoruiviewservice") ||
                bid == "com.apple.textinputswitcher" ||
                bid == "com.apple.textinputmenuagent" ||
                bid.contains(".inputmethod.")
        }
    }

    /// Captures an entire macOS display (Full Remote Desktop mode) using `SCContentFilter(display:excludingWindows:)`.
    func startDesktopCapture(
        display: SCDisplay,
        windowID: UInt32,
        fps: Int = 45,
        scaleFactor: CGFloat = 2.0,
        excludeInputHUDs: Bool = true
    ) async throws {
        await stopCapture()
        var excludedWindows: [SCWindow] = []
        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
            excludedWindows = Self.buildDesktopExcludedWindows(
                excludeInputHUDs: excludeInputHUDs,
                content: content
            )
        }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let filterScale = CGFloat(max(1.0, filter.pointPixelScale))

        self.desktopDisplayID = display.displayID
        self.desktopExcludeInputHUDs = excludeInputHUDs

        self.targetWindowID = windowID
        self.currentFPS = fps
        self.isFloatingPopover = false
        self.isNativeMenuPopover = false
        self.hasDetectedAlphaTrim = false
        self.pixelCropRect = nil
        self.cropPool = nil
        self.lastEncodedPixelBuffer = nil
        self.lastEncodedPTS = .invalid
        self.encodedFrameCount = 0
        self.resizeDropBudget = 0
        self.captureScaleFactor = min(scaleFactor, filterScale)
        let logicalSize = CGSize(width: CGFloat(display.width), height: CGFloat(display.height))
        self.lastTrackedSize = logicalSize

        let reportedW = max(2, Int(logicalSize.width * 2.0) & ~1)
        let reportedH = max(2, Int(logicalSize.height * 2.0) & ~1)
        self.encodedWidth = UInt16(reportedW)
        self.encodedHeight = UInt16(reportedH)
        self.forceNextKeyframe = true

        resetRateControl()
        let (encW, encH) = try activateStartEncoder(for: logicalSize, fps: fps)

        let effFPS = effectiveTargetFPS(baseFPS: fps, encodedPixels: encW * encH)
        let config = SCStreamConfiguration()
        config.width = encW
        config.height = encH
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effFPS))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        Self.applyCanonicalSRGBStreamConfig(config, isBGRA: false)
        config.showsCursor = false
        config.queueDepth = 3
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
            config.shouldBeOpaque = true
            config.presenterOverlayPrivacyAlertSetting = .never
        }

        self.currentFilter = filter
        self.currentConfig = config

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        captureQueue.sync {
            self.stream = scStream
        }
        do {
            try await scStream.startCapture()
        } catch {
            captureQueue.sync {
                if self.stream === scStream {
                    self.stream = nil
                }
            }
            throw error
        }

        scheduleInitialScreenshotFallbacks(scStream: scStream, filter: filter, config: config)
    }

    /// Live-updates the active desktop `SCStream`'s `SCContentFilter` so newly created or rebuilt
    /// privacy black-screen overlays are excluded without restarting the stream.
    func refreshDesktopExcludedWindows() async {
        let snapshot: (SCStream, CGDirectDisplayID, Bool)? = captureQueue.sync {
            guard let activeStream = self.stream, let did = self.desktopDisplayID else { return nil }
            return (activeStream, did, self.desktopExcludeInputHUDs)
        }
        guard let (activeStream, displayID, excludeHUDs) = snapshot else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first
        else {
            return
        }
        let excludedWindows = Self.buildDesktopExcludedWindows(excludeInputHUDs: excludeHUDs, content: content)
        let newFilter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        do {
            try await activeStream.updateContentFilter(newFilter)
            captureQueue.sync {
                guard self.stream === activeStream else { return }
                self.currentFilter = newFilter
                self.forceNextKeyframe = true
            }
            OpenUULogger.shared.info(
                "PRIVACY",
                "updated desktop SCContentFilter excluded=\(excludedWindows.count) privacyOverlays=\(PrivacyScreenManager.currentOverlayWindowIDs().count)"
            )
        } catch {
            OpenUULogger.shared.warn("PRIVACY", "updateContentFilter failed error=\(error.localizedDescription)")
        }
    }

    func checkWindowSizeNow() {
        captureQueue.async { [weak self] in
            guard let self, self.targetWindowID != 0, !self.isFloatingPopover else { return }
            self.checkWindowSizeOnQueue(windowID: self.targetWindowID, fps: self.currentFPS)
        }
    }

    func updateWindowLogicalSize(_ logicalSize: CGSize) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.handleDetectedWindowLogicalSize(logicalSize, fps: self.currentFPS)
        }
    }

    private func checkWindowSizeOnQueue(windowID: UInt32, fps: Int) {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = infoList.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: boundsDict),
              rect.width >= 60, rect.height >= 60 else {
            return
        }
        handleDetectedWindowLogicalSize(rect.size, fps: fps)
    }

    private func handleDetectedWindowLogicalSize(_ newLogicalSize: CGSize, fps: Int, forceReconfigure: Bool = false) {
        let minW: CGFloat = isFloatingPopover ? 40 : 60
        let minH: CGFloat = isFloatingPopover ? 22 : 60
        guard newLogicalSize.width >= minW,
              newLogicalSize.height >= minH,
              let stream = self.stream,
              let cfg = self.currentConfig else {
            return
        }
        let sizeChanged = abs(newLogicalSize.width - self.lastTrackedSize.width) > 2 ||
                          abs(newLogicalSize.height - self.lastTrackedSize.height) > 2
        guard sizeChanged || forceReconfigure else { return }
        self.lastTrackedSize = newLogicalSize
        let reportedW = max(2, Int(newLogicalSize.width * 2.0) & ~1)
        let reportedH = max(2, Int(newLogicalSize.height * 2.0) & ~1)
        self.encodedWidth = UInt16(reportedW)
        self.encodedHeight = UInt16(reportedH)

        let (encW, encH) = effectiveEncodeDimensions(for: newLogicalSize)
        guard encW != Int(self.activeEncoderWidth) || encH != Int(self.activeEncoderHeight) ||
              encW != self.expectedCaptureWidth || encH != self.expectedCaptureHeight || forceReconfigure else { return }

        let resized = encW != expectedCaptureWidth || encH != expectedCaptureHeight
        if resized {
            // Old-size buffers cannot be replayed into the replacement encoder.
            lastEncodedPixelBuffer = nil
            idleRefineWorkItem?.cancel()
            idleRefineWorkItem = nil
            idleRefinement.reset()
            resizeDropBudget = networkTier == .wanRelay || activeTransportBudget != nil ? max(1, fps / 6) : 6
        }
        if isFloatingPopover {
            self.pixelCropRect = nil
            self.cropPool = nil
            self.hasDetectedAlphaTrim = isNativeMenuPopover
        }
        self.expectedCaptureWidth = encW
        self.expectedCaptureHeight = encH
        self.forceNextKeyframe = true
        cfg.width = encW
        cfg.height = encH
        if clientQuality.mode == .locked || originalRelayBitrate != nil || (directDetail && activeTransportBudget != nil) {
            // A window resize can change the detail cap without a new budget.
            let effFPS = effectiveTargetFPS(baseFPS: fps, encodedPixels: encW * encH)
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effFPS))
        }
        self.invalidateAllEncoders()
        do {
            try activateEncoder(width: Int32(encW), height: Int32(encH), fps: fps)
        } catch {
            if leaveNativeSize(longEdge: max(encW, encH)) {
                handleDetectedWindowLogicalSize(newLogicalSize, fps: fps, forceReconfigure: true)
                return
            }
            OpenUULogger.shared.error("CAPTURE", "encoder resize failed code=\((error as NSError).code)")
            stream.stopCapture(completionHandler: nil)
            self.stream(stream, didStopWithError: error)
            return
        }
        applyStreamConfiguration(stream, cfg)
        if (resized && networkTier == .wanRelay) || networkTier == .wanDirect {
            // A static desktop may not send another damage event after a
            // resize or codec change. A normal first frame cancels this retry.
            let generation = encoderGeneration
            captureQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard let self, self.encoderGeneration == generation, self.forceNextKeyframe else { return }
                self.requestKeyframeOnQueue()
            }
        }
    }

    /// Never let an earlier, slower upgrade finish after a bandwidth drop.
    /// Changes made during an outstanding update are applied in one follow-up.
    private func applyStreamConfiguration(_ stream: SCStream, _ cfg: SCStreamConfiguration, retry: Bool = true) {
        if updatingConfig {
            configDirty = true
            return
        }
        updatingConfig = true
        configDirty = false
        stream.updateConfiguration(cfg) { [weak self] error in
            let code = (error as NSError?)?.code
            self?.captureQueue.async { [weak self] in
                guard let self, self.stream === stream else { return }
                self.updatingConfig = false
                if let code {
                    OpenUULogger.shared.warn("CAPTURE", "stream configuration failed code=\(code)")
                }
                if self.configDirty {
                    self.applyStreamConfiguration(stream, cfg)
                } else if code != nil && retry {
                    self.applyStreamConfiguration(stream, cfg, retry: false)
                }
            }
        }
    }

    func setDynamicResolutionEnabled(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            guard let self, self.dynamicResolutionEnabled != enabled else { return }
            self.dynamicResolutionEnabled = enabled
            if self.networkTier == .wanDirect {
                self.reconcileLiveStreamParameters(allowDirectUpgrade: true)
            } else {
                self.handleDetectedWindowLogicalSize(self.lastTrackedSize, fps: self.currentFPS, forceReconfigure: true)
            }
        }
    }

    static func lanRTTBucket(_ ms: UInt32) -> Int {
        ms >= 160 ? 3 : (ms >= 140 ? 2 : (ms >= 65 ? 1 : 0))
    }

    func setNetworkTier(_ tier: StreamNetworkTier, rttMs: UInt32 = 0) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let previousTier = self.networkTier
            let previousProfile = self.directProfile
            let previousRTT = self.linkRTTMs
            self.networkTier = tier
            self.linkRTTMs = rttMs
            if previousTier != tier {
                self.cancelIdleCadence()
                // A live fallback needs the same slow start as a new relay session.
                // On a direct upgrade, retire relay timers without losing a pending IDR.
                let needsKeyframe = self.pendingKeyframe != nil
                self.clearWANTimers()
                self.resetRateControl()
                self.reconcileLiveStreamParameters()
                if needsKeyframe { self.requestKeyframeOnQueue() }
                return
            } else if tier == .wanRelay {
                if self.activeTransportBudget != nil {
                    guard self.usesOriginalRelayRamp,
                          Self.originalRelayFPS(previousRTT) != Self.originalRelayFPS(rttMs) else { return }
                } else {
                    let profile = RelayRTTProfile.resolve(rttMs, previous: self.relayProfile)
                    guard profile != self.relayProfile else { return }
                    self.relayProfile = profile
                }
            } else if tier == .wanDirect {
                let profile = DirectRTTProfile.resolve(rttMs, previous: previousProfile)
                self.directRTT = profile
                guard profile != previousProfile else { return }
            } else {
                guard Self.lanRTTBucket(previousRTT) != Self.lanRTTBucket(rttMs) else { return }
            }
            self.reconcileLiveStreamParameters()
        }
    }

    func setClientQuality(_ quality: ClientStreamQualityConfig) {
        captureQueue.async { [weak self] in
            guard let self, self.clientQuality != quality else { return }
            let manualChange = self.clientQuality.mode != quality.mode
            self.clientQuality = quality
            let priorEncoder = self.encoderGeneration
            self.reconcileLiveStreamParameters(allowDirectUpgrade: manualChange)
            // Automatic bitrate/fps refreshes are live VT updates. A rebuilt
            // encoder already forces an IDR and has its own static fallback.
            if self.networkTier == .wanDirect && (!manualChange || self.encoderGeneration != priorEncoder) { return }
            if self.activeTransportBudget == nil { self.requestKeyframeOnQueue() }
        }
    }

    private func clearWANTimers() {
        pendingDirectResize?.cancel()
        pendingDirectResize = nil
        pendingKeyframe?.cancel()
        pendingKeyframe = nil
        keyframePolicy = WANKeyframePolicy()
        pendingResize?.cancel()
        pendingResize = nil
        relayResize = RelayResizePolicy()
        pendingCCFloorCheck?.cancel()
        pendingCCFloorCheck = nil
        ccBelowFloorSince = nil
        pendingNativeDetail?.cancel()
        pendingNativeDetail = nil
        wanStatsStart = 0
        wanStatsBytes = 0
        wanStatsFrames = 0
        wanStatsIDRs = 0
    }

    func setRelayBudget(_ budget: RelayStreamBudget?) {
        captureQueue.async { [weak self] in
            guard let self, self.networkTier != .lan else { return }
            // On direct paths the final dimensions also depend on both peers'
            // RTT. Delay grow-only changes once, after combining all limits.
            let immediate = self.networkTier == .wanRelay
                ? self.relayResize.apply(budget, previous: self.relayBudget)
                : budget
            if self.relayResize.pending == nil {
                self.pendingResize?.cancel()
                self.pendingResize = nil
            } else if self.pendingResize == nil {
                let resize = DispatchWorkItem { [weak self] in
                    guard let self, self.networkTier == .wanRelay else { return }
                    self.pendingResize = nil
                    guard let next = self.relayResize.finish() else { return }
                    self.relayBudget = next
                    self.reconcileLiveStreamParameters()
                }
                self.pendingResize = resize
                // The transport already confirmed the low-tier probe. Restore
                // text detail promptly without restarting on every higher tier.
                let recoverDetail = self.clientQuality.mode == .high && (self.relayBudget?.maxLongEdge ?? 0) <= 960
                self.captureQueue.asyncAfter(deadline: .now() + .milliseconds(recoverDetail ? 600 : 2000), execute: resize)
            }
            guard immediate != self.relayBudget else { return }
            let previous = self.relayBudget
            self.relayBudget = immediate
            if (previous == nil) != (immediate == nil) { self.resetRateControl() }
            // Auto's larger capture size has already passed the core's stability timer.
            let stableUpgrade = self.autoDirectBudget != nil && (immediate?.maxLongEdge ?? 0) > (previous?.maxLongEdge ?? 0)
            self.reconcileLiveStreamParameters(allowDirectUpgrade: stableUpgrade)
            // A motionless desktop emits no more capture events. Give the
            // encoder a chance to refine the cached image at each higher rate.
            if self.usesOriginalRelayRamp || self.autoDirectBudget != nil, let previous, let immediate,
               immediate.maxBitrateKbps > previous.maxBitrateKbps, self.lastEncodedPixelBuffer != nil {
                self.scheduleIdleRefinement()
            }
        }
    }

    private func resetRateControl() {
        relayProfile = RelayRTTProfile.resolve(linkRTTMs)
        if networkTier == .wanDirect && directRTT == nil { directRTT = .resolve(linkRTTMs) }
        // With a transport budget, Rust owns the ramp and bitrate backoff. Keep the
        // local controller for uncapped paths and older peers.
        rateControl = CaptureRateControl(isRelay: networkTier == .wanRelay && !isFloatingPopover && activeTransportBudget == nil)
        scheduleRateUpdate()
        scheduleNativeDetailCheck()
    }

    private func scheduleRateUpdate() {
        rateUpdate?.cancel()
        rateUpdate = nil
        guard let delay = rateControl.nextDelayMs else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rateUpdate = nil
            self.rateControl.advance()
            self.reconcileLiveStreamParameters()
            self.scheduleRateUpdate()
        }
        rateUpdate = item
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: item)
    }

    func handleCongestion() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if !self.isFloatingPopover && self.activeTransportBudget == nil {
                let previousLevel = self.congestionLevel
                self.rateControl.recordCongestion()
                if self.congestionLevel != previousLevel {
                    self.reconcileLiveStreamParameters()
                }
                self.scheduleRateUpdate()
            }

            // A new direct budget may have already recreated this encoder.
            // Don't race its first damage frame with another screenshot.
            if self.networkTier != .wanDirect || !self.forceNextKeyframe {
                self.requestKeyframeOnQueue(urgent: self.networkTier == .wanDirect)
            }
        }
    }

    private func reconcileLiveStreamParameters(allowDirectUpgrade: Bool = false) {
        refreshCCFloorState()
        scheduleNativeDetailCheck()
        var (encW, encH) = effectiveEncodeDimensions(for: lastTrackedSize)
        let previousEdge = max(expectedCaptureWidth, expectedCaptureHeight)
        if networkTier == .wanDirect, !allowDirectUpgrade, !isFloatingPopover,
           compressionSession != nil, previousEdge > 0, max(encW, encH) > previousEdge,
           prefersHEVC == activeEncoderRequestedHEVC {
            if pendingDirectResize == nil {
                // Unchanged RTT is not periodically re-sent. Re-evaluate the
                // latest limits on a timer instead of waiting for another event.
                let upgrade = DispatchWorkItem { [weak self] in
                    guard let self, self.networkTier == .wanDirect else { return }
                    self.pendingDirectResize = nil
                    self.reconcileLiveStreamParameters(allowDirectUpgrade: true)
                }
                pendingDirectResize = upgrade
                // Rust has already verified forward progress. Batch adjacent
                // recovery tiers; wait longer before stepping locked CC back up to 4K
                // so transient BWE spikes don't trigger resize IDRs.
                let isLockedCC = clientQuality.mode == .locked && activeTransportBudget?.cc == true
                let delay = (directDetail && !isLockedCC) ? 900 : 2250
                captureQueue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: upgrade)
            }
            (encW, encH) = (expectedCaptureWidth, expectedCaptureHeight)
        } else {
            pendingDirectResize?.cancel()
            pendingDirectResize = nil
        }
        let effFPS = effectiveTargetFPS(baseFPS: currentFPS, encodedPixels: encW * encH)
        let interval = CMTime(value: 1, timescale: CMTimeScale(effFPS))
        let fpsChanged = currentConfig?.minimumFrameInterval != interval
        if fpsChanged { currentConfig?.minimumFrameInterval = interval }
        // Compare capture dimensions and requested codec. A trimmed menu or a
        // working H.264 fallback must survive a bitrate-only update.
        let dimsOrCodecChanged =
            compressionSession == nil ||
            encW != expectedCaptureWidth ||
            encH != expectedCaptureHeight ||
            prefersHEVC != activeEncoderRequestedHEVC

        if dimsOrCodecChanged {
            handleDetectedWindowLogicalSize(lastTrackedSize, fps: effFPS, forceReconfigure: true)
        } else {
            if let session = compressionSession, activeEncoderWidth > 0, activeEncoderHeight > 0 {
                applyDynamicBitrateProperties(
                    session: session,
                    width: activeEncoderWidth,
                    height: activeEncoderHeight,
                    fps: effFPS
                )
            }
            if fpsChanged, let stream, let cfg = currentConfig {
                self.applyStreamConfiguration(stream, cfg)
            }
        }
    }

    func setTargetFPS(_ fps: Int) {
        let clamped = max(20, min(60, fps))
        captureQueue.async { [weak self] in
            guard let self, self.currentFPS != clamped else { return }
            self.currentFPS = clamped
            let effFPS = self.effectiveTargetFPS(
                baseFPS: clamped, encodedPixels: self.expectedCaptureWidth * self.expectedCaptureHeight
            )
            guard let stream = self.stream, let cfg = self.currentConfig else { return }
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effFPS))
            if let session = self.compressionSession, self.activeEncoderWidth > 0, self.activeEncoderHeight > 0 {
                self.applyDynamicBitrateProperties(
                    session: session,
                    width: self.activeEncoderWidth,
                    height: self.activeEncoderHeight,
                    fps: effFPS
                )
            }
            self.applyStreamConfiguration(stream, cfg)
        }
    }

    func computeDataRateLimits(targetBitrate: Int) -> [(bytes: Int, seconds: Double)] {
        let isCCDirect = networkTier == .wanDirect && activeTransportBudget?.cc == true
        let isBackgroundWAN = networkTier != .lan && usesBackgroundBitrate
        let burstMultiplier: Double = if isBackgroundWAN || networkTier == .wanRelay {
            1.15
        } else if isCCDirect {
            1.5
        } else {
            1.6
        }
        // Restore the small keyframe allowance on the Original ramp. Keep
        // explicit viewer limits and non-CC budgets as hard 1x peaks; CC direct
        // links rely on the 2.5x/128KB RTP pacer and allow a 1.5x 1s burst peak.
        let peakCap: Int? = if usesOriginalRelayRamp {
            clientQuality.maxBitrateKbps > 0 ? clientQuality.maxBitrateKbps * 125 : nil
        } else if isCCDirect {
            activeTransportBudget.map { Int(Double($0.maxBitrateKbps) * 125.0 * burstMultiplier) }
        } else {
            originalRelayBitrate.map { $0 / 8 } ?? activeTransportBudget.map { $0.maxBitrateKbps * 125 }
        }
        let peakBytesPerSec = min(
            max(activeTransportBudget == nil ? 50_000 : 12_500, Int(Double(targetBitrate) / 8.0 * burstMultiplier)),
            peakCap ?? Int.max
        )
        // Pair a short 200 ms burst cap with the 1 s window on non-CC direct/LAN paths so sudden scene cuts
        // don't emit oversized single frames. Also cap WAN background windows at <= 48 KB per 200 ms window
        // (one frame at 5 fps) so unfocused windows cannot emit 120–170 KB IDRs that starve the focused
        // window and collapse BWE. Keep 1 s only on active WAN Relay (keyframe allowance) and active CC direct
        // (where RTP pacer 2.5x / 128KB burst absorbs motion spikes without crushing scrolling detail).
        if isBackgroundWAN {
            let maxBackgroundIDRBytes = 48_000
            let shortWindowBytes = min(
                peakBytesPerSec,
                maxBackgroundIDRBytes,
                max(4_096, Int(Double(peakBytesPerSec) * 0.24))
            )
            return [(shortWindowBytes, 0.2), (peakBytesPerSec, 1.0)]
        } else if networkTier == .wanRelay || isCCDirect {
            return [(peakBytesPerSec, 1.0)]
        } else {
            // Foreground healthy LAN gets a modest short-window headroom bump (0.24 -> 0.28)
            // so scrolling first-frame detail stays crisp while keeping the 1 s ceiling intact.
            let isHealthyForegroundLAN = networkTier == .lan
                && desktopActivityState == .active
                && congestionLevel == 0
                && linkRTTMs < 160
            let shortWindowRatio = isHealthyForegroundLAN ? 0.28 : 0.24
            let shortWindowBytes = min(peakBytesPerSec, max(4_096, Int(Double(peakBytesPerSec) * shortWindowRatio)))
            return [(shortWindowBytes, 0.2), (peakBytesPerSec, 1.0)]
        }
    }

    func applyDynamicBitrateProperties(session: VTCompressionSession, width: Int32, height: Int32, fps: Int) {
        let targetBitrate = computeTargetBitrate(width: width, height: height, fps: fps)
        let dataRateLimits = computeDataRateLimits(targetBitrate: targetBitrate)
            .flatMap { [$0.bytes as CFNumber, $0.seconds as CFNumber] } as CFArray
        let fpsStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        // Ultra-long GOP: never inject periodic 60s IDR spikes that cause text breathing or waste WAN budget;
        // keyframes are emitted strictly on stream start, encoder resize/codec switch, or explicit client recovery.
        if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: Int32.max as CFNumber) != noErr {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 100_000 as CFNumber)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 0.0 as CFNumber)
        let rateStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrate as CFNumber)
        let peakStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits)
        if fpsStatus != noErr || rateStatus != noErr || peakStatus != noErr {
            OpenUULogger.shared.warn("CAPTURE", "VT limits status fps=\(fpsStatus) average=\(rateStatus) peak=\(peakStatus)")
        }
    }

    func computeTargetBitrate(width: Int32, height: Int32, fps: Int) -> Int {
        let pixels = Int(width) * Int(height)
        let background = desktopActivityState == .background
        let normalFPS = background ? normalTargetFPS(baseFPS: currentFPS, encodedPixels: pixels) : fps
        let normal = targetBitrate(pixels: pixels, fps: normalFPS)
        // Non-CC transport reports only the already divided per-window allowance.
        let target = usesBackgroundBitrate ? min(normal, max(activeTransportBudget == nil ? 200_000 : 1, normal * 3 / 10)) : normal
        guard let share = bitrateShare, let budget = activeTransportBudget, budget.cc else { return target }
        return min(target, budget.totalBitrateKbps * 1000 * (share.priority ? 10 : 3) / share.totalWeight)
    }

    private func targetBitrate(pixels: Int, fps: Int) -> Int {
        if !usesOriginalRelayRamp, let bps = originalRelayBitrate { return bps }
        // A lower cadence is intended to spend more bits on each frame.
        // Derive the normal target first, then apply both negotiated limits.
        let bitrateFPS = directDetail && (activeTransportBudget != nil || clientQuality.mode == .locked)
            ? max(fps, min(currentFPS, directProfile.maxFPS)) : fps
        let fpsFactor = 0.25 + 0.75 * (Double(max(20, min(60, bitrateFPS))) / 60.0)
        var bps: Int
        switch networkTier {
        case .lan:
            let base60 = min(16_000_000, max(6_000_000, Int(Double(pixels) * 4.2)))
            bps = max(4_000_000, Int(Double(base60) * fpsFactor))
        case .wanDirect:
            let base45 = min(6_500_000, max(2_400_000, Int(Double(pixels) * 2.1)))
            bps = max(1_800_000, Int(Double(base45) * fpsFactor))
        case .wanRelay:
            if usesOriginalRelayRamp {
                bps = min(4_900_000, max(1_200_000, Int(Double(pixels) * 2.1)))
            } else {
                let perPixel = activeTransportBudget == nil ? 2.1 : 2.25
                bps = min(9_500_000, max(1_500_000, Int(Double(pixels) * perPixel)))
            }
        }

        if networkTier == .wanDirect, let budget = activeTransportBudget, budget.cc,
           clientQuality.mode == .auto || clientQuality.mode == .high || clientQuality.mode == .locked {
            // On cc=true RTP direct links, RtpRate already reserves 15% headroom and enforces
            // quality ceilings. Follow the BWE budget directly (capped only by a content-based
            // upper bound up to 30 Mbps) so motion/scrolling stays crisp when bandwidth allows.
            let contentCap = min(30_000_000, max(1_000_000, Int(Double(pixels) * 5.0 * fpsFactor)))
            bps = min(budget.maxBitrateKbps * 1_000, contentCap)
        } else {
            switch clientQuality.mode {
            case .auto:
                if networkTier == .wanRelay {
                    if activeTransportBudget == nil { bps = min(bps, relayProfile.maxAutoBitrate) }
                } else if (networkTier == .wanDirect && directProfile == .reducedBitrate)
                             || (networkTier == .lan && linkRTTMs >= 160) {
                    bps = min(bps, 1_800_000)
                }
            case .high, .locked:
                let hiTarget = Int(Double(pixels) * (networkTier == .lan ? 4.2 : 2.3) * fpsFactor)
                let hiCap = switch networkTier {
                case .lan: 16_000_000
                case .wanDirect: 10_000_000
                case .wanRelay: usesOriginalRelayRamp ? 4_900_000 : 9_500_000
                }
                bps = min(hiCap, max(bps, hiTarget))
            case .balanced:
                let bal = max(1_200_000, Int(Double(pixels) * 1.85 * fpsFactor))
                bps = min(bps, min(3_600_000, bal))
            case .smooth:
                let sm = max(750_000, Int(Double(pixels) * 1.25 * fpsFactor))
                bps = min(bps, min(1_750_000, sm))
            case .low:
                let lo = max(450_000, Int(Double(pixels) * 0.90 * fpsFactor))
                bps = min(bps, min(920_000, lo))
            }
        }

        if congestionLevel == 1 {
            bps = Int(Double(bps) * 0.78)
        } else if congestionLevel == 2 {
            bps = Int(Double(bps) * 0.58)
        } else if congestionLevel >= 3 {
            bps = Int(Double(bps) * 0.42)
        }

        if let ramp = rateControl.ramp, networkTier == .wanRelay {
            // Fallback for peers without a transport budget.
            let cap = usesOriginalRelayRamp ? (ramp == .initial ? 1_200_000 : 2_600_000) : ramp.rawValue
            bps = min(bps, cap)
        }

        if clientQuality.maxBitrateKbps > 0 {
            let clientCap = clientQuality.maxBitrateKbps * 1_000
            if usesOriginalRelayRamp { return min(bps, clientCap, originalRelayBitrate ?? Int.max) }
            bps = min(bps, max(activeTransportBudget == nil ? 350_000 : 100_000, clientCap))
        }
        if let budget = activeTransportBudget { return min(bps, budget.maxBitrateKbps * 1_000) }
        return max(networkTier == .wanRelay ? 280_000 : 350_000, bps)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        captureQueue.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.stream = nil
            let winID = self.targetWindowID
            let desc = error.localizedDescription
            OpenUULogger.shared.warn("CAPTURE", "SCStream stopped win=\(winID) error=\(desc)")
            self.onStreamStopped?(winID, desc)
        }
    }

    deinit {
        invalidateAllEncoders()
    }

    private func invalidateAllEncoders() {
        encoderGeneration &+= 1
        for session in encoderCache.values {
            VTCompressionSessionInvalidate(session)
        }
        encoderCache.removeAll()
        compressionSession = nil
        activeEncoderWidth = 0
        activeEncoderHeight = 0
    }

    @discardableResult
    private func encodeFrame(
        session: VTCompressionSession,
        imageBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        frameProperties: CFDictionary?,
        refinementSequence: UInt64? = nil
    ) -> OSStatus {
        let generation = encoderGeneration
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            // Do not emit a delayed VT callback after a resize, stop or codec change.
            let wrapped = SendableSampleBuffer(value: sampleBuffer)
            self.captureQueue.async { [weak self] in
                guard let self, self.encoderGeneration == generation,
                      self.stream != nil, !self.streamPaused else { return }
                self.handleEncodedSampleBuffer(wrapped.value, refinementSequence: refinementSequence)
            }
        }
        if status == noErr, frameProperties != nil, coalesceKeyframes {
            keyframePolicy.submitted(at: ProcessInfo.processInfo.systemUptime)
            pendingKeyframe?.cancel()
            pendingKeyframe = nil
        }
        if status == noErr { armIdleCadence() }
        return status
    }

    /// 每次成功送编后重新计时；到点时还没有新帧，就把最后一帧再编一次。
    private func armIdleCadence() {
        idleCadenceWorkItem?.cancel()
        idleCadenceWorkItem = nil
        let frameInterval = currentConfig?.minimumFrameInterval.seconds ?? 0
        guard let interval = idleCadenceInterval(frameInterval: frameInterval) else { return }
        let generation = encoderGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleCadenceWorkItem = nil
            let currentInterval = self.currentConfig?.minimumFrameInterval.seconds ?? 0
            guard self.encoderGeneration == generation,
                  self.idleCadenceInterval(frameInterval: currentInterval) != nil else { return }
            self.encodeCachedFrame()
        }
        idleCadenceWorkItem = item
        captureQueue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    /// 发送队列积压时留住最新画面，等队列发完再编。屏幕可能就此静止，不能指望下一帧补上。
    private func deferEncodeIfPaused(_ buffer: CVPixelBuffer) -> Bool {
        guard isEncodePaused?(targetWindowID) == true else { return false }
        lastEncodedPixelBuffer = buffer
        guard pausedEncodeRetry == nil else { return true }
        let generation = encoderGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pausedEncodeRetry = nil
            // 编码器刚重建时，旧尺寸的画面不能再用，重新要一帧。
            guard self.encoderGeneration == generation else {
                self.requestKeyframeOnQueue(urgent: true)
                return
            }
            if self.encodeCachedFrame() { self.scheduleIdleRefinement() }
        }
        pausedEncodeRetry = item
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(10), execute: item)
        return true
    }

    @discardableResult
    private func encodeCachedFrame() -> Bool {
        guard !streamPaused, stream != nil, let session = compressionSession,
              let buffer = lastEncodedPixelBuffer else { return false }
        if deferEncodeIfPaused(buffer) { return true }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let pts = lastEncodedPTS.isValid
            ? CMTimeMaximum(now, CMTimeAdd(lastEncodedPTS, CMTime(value: 1, timescale: 1_000)))
            : now
        lastEncodedPTS = pts
        recordCaptureTimestamp(for: pts, epochUS: nextMonotonicEpochUS())
        let props = forceNextKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = encodeFrame(session: session, imageBuffer: buffer, presentationTimeStamp: pts, frameProperties: props)
        if status == noErr { forceNextKeyframe = false }
        return status == noErr
    }

    private func cancelIdleCadence() {
        idleCadenceWorkItem?.cancel()
        idleCadenceWorkItem = nil
    }

    func setStreamPaused(_ paused: Bool) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let wasPaused = self.streamPaused
            self.mobilePaused = paused
            self.updatePauseState(wasPaused)
        }
    }

    func setDesktopActivity(_ activity: WindowStreamActivityState, share: WindowBitrateShare?) {
        captureQueue.async { [weak self] in self?.applyDesktopActivity(activity, share: share) }
    }

    // Capture queue only. Change pacing in place, even during a pending resolution upgrade.
    func applyDesktopActivity(_ activity: WindowStreamActivityState, share: WindowBitrateShare? = nil) {
        let changed = desktopActivityState != activity
        guard !isFloatingPopover, changed || bitrateShare != share else { return }
        let promoted = bitrateShare?.priority == false && share?.priority != false
        bitrateShare = share
        guard changed || activeTransportBudget != nil else { return }
        let wasPaused = streamPaused
        desktopActivityState = activity
        // A static window may change while paused. Resume from a fresh sample or on-demand screenshot.
        if activity == .paused { lastEncodedPixelBuffer = nil }
        if activity != .paused, let cfg = currentConfig, let stream {
            let fps = effectiveTargetFPS(baseFPS: currentFPS, encodedPixels: expectedCaptureWidth * expectedCaptureHeight)
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            if let session = compressionSession, activeEncoderWidth > 0, activeEncoderHeight > 0 {
                applyDynamicBitrateProperties(session: session, width: activeEncoderWidth, height: activeEncoderHeight, fps: fps)
            }
            if changed { applyStreamConfiguration(stream, cfg) }
        }
        if changed { updatePauseState(wasPaused, urgent: true) }
        // A visible background window may have no new screen damage after regaining focus.
        if activity == .active, changed || promoted, !wasPaused, !streamPaused, stream != nil {
            if encodeCachedFrame() {
                scheduleIdleRefinement()
            } else {
                requestKeyframeOnQueue(urgent: true)
            }
        }
    }

    private func updatePauseState(_ wasPaused: Bool, urgent: Bool = false) {
        if streamPaused || desktopActivityState == .background {
            idleRefineWorkItem?.cancel()
            idleRefineWorkItem = nil
            idleRefinement.reset()
            cancelIdleCadence()
        }
        if wasPaused && !streamPaused { requestKeyframeOnQueue(urgent: urgent) }
    }

    func requestKeyframe() {
        captureQueue.async { [weak self] in
            self?.requestKeyframeOnQueue()
        }
    }

    private func requestKeyframeOnQueue(urgent: Bool = false) {
        guard !streamPaused, stream != nil else { return }
        // A second surface request can arrive before the first IDR has
        // crossed a cellular path. Preserve one retry for an idle screen.
        // New encoders and broken direct reference chains go first.
        if coalesceKeyframes && !urgent && !(networkTier == .wanDirect && forceNextKeyframe) {
            let now = ProcessInfo.processInfo.systemUptime
            let budgetBps = activeTransportBudget.map { $0.maxBitrateKbps * 1_000 } ?? 0
            // Ignore PLI/keyframe requests arriving while the previous IDR is still serializing
            // on the wire so one loss burst cannot queue a chain of back-to-back IDRs.
            if keyframePolicy.inFlightRemaining(at: now, budgetBps: budgetBps) > 0 {
                return
            }
            let wait = keyframePolicy.wait(at: now, rttMs: linkRTTMs, budgetBps: budgetBps)
            if wait > 0 {
                guard pendingKeyframe == nil else { return }
                let item = DispatchWorkItem { [weak self] in
                    self?.pendingKeyframe = nil
                    self?.requestKeyframeOnQueue()
                }
                pendingKeyframe = item
                captureQueue.asyncAfter(deadline: .now() + wait, execute: item)
                return
            }
        }
        self.forceNextKeyframe = true
        // Static windows and right-click context menus stop emitting SCStream frames once painted (.idle).
        // Immediately re-encode the latest captured buffer as an IDR keyframe so newly attached client surfaces
        // render static menus and dialogs instantaneously without waiting for screen damage!
        if let session = self.compressionSession, let buf = self.lastEncodedPixelBuffer {
            self.forceNextKeyframe = false
            let baseSec = (self.lastEncodedPTS.isValid && self.lastEncodedPTS.timescale > 0)
                ? self.lastEncodedPTS.seconds
                : CMClockGetTime(CMClockGetHostTimeClock()).seconds
            let nextPTS = CMTime(seconds: baseSec + 0.002, preferredTimescale: 1_000_000)
            self.lastEncodedPTS = nextPTS
            recordCaptureTimestamp(for: nextPTS, epochUS: nextMonotonicEpochUS())
            let props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            self.encodeFrame(
                session: session,
                imageBuffer: buf,
                presentationTimeStamp: nextPTS,
                frameProperties: props
            )
            // Follow up static forced IDRs with multi-pass residual refinement so constrained WAN streams
            // sharpen dense static text without waiting for further window damage.
            self.scheduleIdleRefinement()
        } else if let activeStream = self.stream,
                  let filter = self.currentFilter,
                  let cfg = self.currentConfig {
            // No frame has been delivered by SCStream yet (e.g. completely static Image Viewer): capture on demand!
            let generation = encoderGeneration
            Task { [weak self] in
                guard let self,
                      let shotBuffer = try? await SCScreenshotManager.captureSampleBuffer(
                          contentFilter: filter,
                          configuration: cfg
                      ) else { return }
                let wrapped = SendableSampleBuffer(value: shotBuffer)
                self.captureQueue.async { [weak self] in
                    guard let self, self.stream === activeStream, self.encoderGeneration == generation,
                          self.lastEncodedPixelBuffer == nil else { return }
                    self.forceNextKeyframe = true
                    self.encodeCapturedSampleBuffer(wrapped.value, ignoreIdleStatus: true)
                }
            }
        }
    }

    func stopCapture() async {
        let activeStream: SCStream? = captureQueue.sync {
            let cur = self.stream
            self.stream = nil
            self.currentFilter = nil
            self.currentConfig = nil
            self.desktopDisplayID = nil
            self.updatingConfig = false
            self.configDirty = false
            self.rateUpdate?.cancel()
            self.rateUpdate = nil
            self.rateControl = CaptureRateControl(isRelay: false)
            self.clearWANTimers()
            self.directRTT = nil
            self.idleRefineWorkItem?.cancel()
            self.idleRefineWorkItem = nil
            self.pausedEncodeRetry?.cancel()
            self.pausedEncodeRetry = nil
            self.idleRefinement.reset()
            self.cancelIdleCadence()
            self.lastEncodedPixelBuffer = nil
            self.cropPool = nil
            self.invalidateAllEncoders()
            return cur
        }
        if let activeStream {
            try? await activeStream.stopCapture()
        }
    }

    private func activateStartEncoder(for logicalSize: CGSize, fps: Int) throws -> (w: Int, h: Int) {
        var size = effectiveEncodeDimensions(for: logicalSize)
        do {
            try activateEncoder(width: Int32(size.w), height: Int32(size.h), fps: fps)
        } catch {
            guard leaveNativeSize(longEdge: max(size.w, size.h)) else { throw error }
            size = effectiveEncodeDimensions(for: logicalSize)
            try activateEncoder(width: Int32(size.w), height: Int32(size.h), fps: fps)
        }
        expectedCaptureWidth = size.w
        expectedCaptureHeight = size.h
        return size
    }

    /// Sessions with low-latency rate control do not support this query, but they never run in software.
    /// For the others a missing answer means software.
    static func reportsHardwareEncoder(_ session: VTCompressionSession) -> Bool {
        var value: CFTypeRef?
        let status = VTSessionCopyProperty(
            session,
            key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: kCFAllocatorDefault,
            valueOut: &value
        )
        return status == noErr && (value as? Bool) == true
    }

    private func activateEncoder(width: Int32, height: Int32, fps: Int, forceH264: Bool = false) throws {
        let effFPS = effectiveTargetFPS(baseFPS: fps, encodedPixels: Int(width) * Int(height))
        // Always prefer universally-compatible H.264 for compact floating popovers/context menus so small
        // menu dimensions never hit hardware HEVC minimum-dimension quirks on Apple Silicon or mobile decoders.
        let wantHEVC = !forceH264 && prefersHEVC
        let codecTag = wantHEVC ? "hevc" : "h264"
        let key = "\(codecTag)-\(width)x\(height)"
        if let cached = encoderCache[key] {
            self.compressionSession = cached
            self.activeEncoderWidth = width
            self.activeEncoderHeight = height
            self.activeEncoderRequestedHEVC = prefersHEVC
            applyDynamicBitrateProperties(session: cached, width: width, height: height, fps: effFPS)
            return
        }

        var session: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        let preferredCodec: CMVideoCodecType = wantHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var usingHEVC = wantHEVC
        var lowLatency = true

        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: preferredCodec,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        if wantHEVC && (status != noErr || session == nil) {
            // Some Intel / older macOS GPUs reject low-latency rate control on HEVC; retry hardware HEVC without it.
            let hevcFallbackSpec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
            ]
            lowLatency = false
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: hevcFallbackSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
        }
        if status != noErr || session == nil {
            // Graceful fallback to H.264 if HEVC or hardware encoder is unavailable
            usingHEVC = false
            let h264FallbackSpec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
            ]
            lowLatency = true
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: h264FallbackSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
            if status != noErr || session == nil {
                lowLatency = false
                status = VTCompressionSessionCreate(
                    allocator: kCFAllocatorDefault,
                    width: width,
                    height: height,
                    codecType: kCMVideoCodecType_H264,
                    encoderSpecification: nil,
                    imageBufferAttributes: nil,
                    compressedDataAllocator: nil,
                    outputCallback: nil,
                    refcon: nil,
                    compressionSessionOut: &session
                )
            }
        }
        guard status == noErr, let session else {
            throw NSError(domain: "OpenUUEncoder", code: Int(status))
        }
        // Software encoding cannot keep up at the native size.
        if canLeaveNativeSize(longEdge: Int(max(width, height))), !lowLatency, !Self.reportsHardwareEncoder(session) {
            VTCompressionSessionInvalidate(session)
            throw NSError(domain: "OpenUUEncoder", code: Int(kVTCouldNotFindVideoEncoderErr))
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Explicitly signal canonical sRGB / ITU-R BT.709 colorimetry in H.264/HEVC SPS VUI so client decoders
        // never guess Rec.709 1.96-gamma or BT.601 on desktop UI content.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if usingHEVC {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        applyDynamicBitrateProperties(session: session, width: width, height: height, fps: effFPS)
        VTCompressionSessionPrepareToEncodeFrames(session)
        let actualKey = "\(usingHEVC ? "hevc" : "h264")-\(width)x\(height)"
        encoderCache[actualKey] = session
        self.compressionSession = session
        self.activeEncoderWidth = width
        self.activeEncoderHeight = height
        self.activeEncoderRequestedHEVC = prefersHEVC
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, self.stream === stream else { return }
        let deliveredEpochUS = nextMonotonicEpochUS()
        encodeCapturedSampleBuffer(sampleBuffer, ignoreIdleStatus: false, captureEpochUS: deliveredEpochUS)
    }

    private func encodeCapturedSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        ignoreIdleStatus: Bool,
        captureEpochUS: UInt64? = nil
    ) {
        guard !streamPaused else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              compressionSession != nil else {
            return
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]

        // Skip idle/unchanged frames (unless a keyframe was explicitly requested) to save CPU & LAN bandwidth.
        // While a full-screen privacy black-screen overlay is active on macOS, WindowServer may
        // occasionally mark valid desktop updates as `.idle`; allow a periodic refresh so the
        // remote viewer never freezes on a stale frame.
        let nowWall = CFAbsoluteTimeGetCurrent()
        let privacyOverlayActive = desktopDisplayID != nil && !PrivacyScreenManager.currentOverlayWindowIDs().isEmpty
        if !ignoreIdleStatus,
           !forceNextKeyframe,
           let statusRaw = attachments?.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status == .idle {
            if !privacyOverlayActive || (nowWall - lastEncodedWallTime) < 0.12 {
                return
            }
        }
        lastEncodedWallTime = nowWall

        // Briefly skip old-size frames right after a live capture reconfiguration,
        // but NEVER drop indefinitely on 1x external monitors where SCStream delivers native 1x buffers!
        if resizeDropBudget > 0 && expectedCaptureWidth > 0 && expectedCaptureHeight > 0 {
            let bufW = CVPixelBufferGetWidth(imageBuffer)
            let bufH = CVPixelBufferGetHeight(imageBuffer)
            if abs(bufW - expectedCaptureWidth) > 2 || abs(bufH - expectedCaptureHeight) > 2 {
                resizeDropBudget -= 1
                return
            }
            resizeDropBudget = 0
        }

        // Skip 100% transparent empty popover shells (e.g. WeChat's idle `layer = 3` placeholder overlay whose
        // `kCGWindowAlpha` is 1.0 in WindowServer metadata while every BGRA pixel has `alpha == 0`), preventing
        // a blank `50×50` floating proxy window from spawning on the Client and intercepting clicks!
        if isFloatingPopover && !isNativeMenuPopover && !Self.hasVisibleBGRAPixels(imageBuffer) {
            return
        }

        // On the first frame of a custom floating popover (e.g. WeChat emoji picker / sticker preview / search dropdown),
        // auto-detect transparent custom-shadow padding via the BGRA alpha channel and crop directly!
        if isFloatingPopover && !hasDetectedAlphaTrim {
            hasDetectedAlphaTrim = true
            detectAndTrimTransparentShadowMargin(imageBuffer)
        }

        let bufferToEncode: CVPixelBuffer
        if let crop = pixelCropRect, let cropped = cropBGRAPixelBuffer(imageBuffer, crop: crop) {
            bufferToEncode = cropped
        } else {
            bufferToEncode = imageBuffer
        }
        Self.tagBufferWithCanonicalSRGB(bufferToEncode)

        if deferEncodeIfPaused(bufferToEncode) { return }

        // 保底帧按回调时刻打时间戳，可能比稍后到达的真实帧还晚，这里保证送编时间戳严格递增。
        let capturedPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pts = lastEncodedPTS.isValid && capturedPTS.isValid
            ? CMTimeMaximum(capturedPTS, CMTimeAdd(lastEncodedPTS, CMTime(value: 1, timescale: 1_000)))
            : capturedPTS
        let effectiveCaptureEpochUS = captureEpochUS ?? nextMonotonicEpochUS()
        recordCaptureTimestamp(for: pts, epochUS: effectiveCaptureEpochUS)
        self.lastEncodedPixelBuffer = bufferToEncode
        self.lastEncodedPTS = pts
        let wasFirstFrame = (self.encodedFrameCount == 0)
        self.encodedFrameCount += 1

        guard var activeSession = compressionSession else { return }
        let wasForcedKeyframe = forceNextKeyframe
        var frameProps: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let encodeStatus = encodeFrame(
            session: activeSession,
            imageBuffer: bufferToEncode,
            presentationTimeStamp: pts,
            frameProperties: frameProps
        )
        if encodeStatus != noErr {
            let fallbackW = max(128, activeEncoderWidth > 0 ? activeEncoderWidth : Int32(CVPixelBufferGetWidth(bufferToEncode) & ~1))
            let fallbackH = max(128, activeEncoderHeight > 0 ? activeEncoderHeight : Int32(CVPixelBufferGetHeight(bufferToEncode) & ~1))
            invalidateAllEncoders()
            if (try? activateEncoder(width: fallbackW, height: fallbackH, fps: currentFPS, forceH264: true)) != nil,
               let retrySession = compressionSession {
                activeSession = retrySession
                let retryProps = (wasForcedKeyframe || wasFirstFrame)
                    ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
                    : nil
                encodeFrame(
                    session: activeSession,
                    imageBuffer: bufferToEncode,
                    presentationTimeStamp: pts,
                    frameProperties: retryProps
                )
            } else if leaveNativeSize(longEdge: Int(max(fallbackW, fallbackH))) {
                handleDetectedWindowLogicalSize(lastTrackedSize, fps: currentFPS, forceReconfigure: true)
                return
            }
        }

        // For static floating popovers/context menus, proactively echo a second frame shortly after Frame #1
        // so mobile decoders with 1-frame DPB latency or async Surface creation always render immediately.
        if isFloatingPopover && wasFirstFrame {
            captureQueue.asyncAfter(deadline: .now() + .milliseconds(75)) { [weak self] in
                guard let self, self.encodedFrameCount == 1 else { return }
                self.requestKeyframe()
            }
        }

        // Converge high-frequency text residuals across up to 6 delta passes after motion/scrolling stops.
        scheduleIdleRefinement()
    }

    private func scheduleIdleRefinement() {
        idleRefineWorkItem?.cancel()
        idleRefineWorkItem = nil
        // Direct cadence already refines the same buffer. Don't interleave a second P-frame timer.
        guard idleCadenceWorkItem == nil else {
            idleRefinement.reset()
            return
        }
        let frameInterval = currentConfig?.minimumFrameInterval.seconds ?? 0
        guard let delay = idleRefinementDelay(frameInterval: frameInterval) else {
            idleRefinement.reset()
            return
        }
        let seq = idleRefinement.armForFreshFrame()
        scheduleIdleRefinementPass(sequence: seq, delay: delay)
    }

    private func scheduleIdleRefinementPass(sequence: UInt64, delay: TimeInterval) {
        let generation = encoderGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.streamPaused, self.encoderGeneration == generation else { return }
            let frameInterval = self.currentConfig?.minimumFrameInterval.seconds ?? 0
            guard self.idleCadenceWorkItem == nil,
                  self.idleRefinementDelay(frameInterval: frameInterval) != nil,
                  let session = self.compressionSession,
                  let buf = self.lastEncodedPixelBuffer,
                  self.idleRefinement.takePass(for: sequence) else {
                return
            }
            if self.deferEncodeIfPaused(buf) { return }
            let baseSec = (self.lastEncodedPTS.isValid && self.lastEncodedPTS.timescale > 0)
                ? self.lastEncodedPTS.seconds
                : CFAbsoluteTimeGetCurrent()
            let stepSec = max(0.016, frameInterval > 0 ? frameInterval : 0.033)
            let nextPTS = CMTime(seconds: baseSec + stepSec, preferredTimescale: 1_000_000)
            self.lastEncodedPTS = nextPTS
            self.recordCaptureTimestamp(for: nextPTS, epochUS: self.nextMonotonicEpochUS())
            self.encodeFrame(
                session: session,
                imageBuffer: buf,
                presentationTimeStamp: nextPTS,
                frameProperties: nil,
                refinementSequence: sequence
            )
        }
        idleRefineWorkItem = item
        captureQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private static func hasVisibleBGRAPixels(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return true
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return true }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w > 0, h > 0 else { return false }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, w / 16)
        let stepY = max(1, h / 12)
        var y = stepY / 2
        while y < h {
            let row = y * bpr
            var x = stepX / 2
            while x < w {
                if ptr[row + x * 4 + 3] >= 16 {
                    return true
                }
                x += stepX
            }
            y += stepY
        }
        return false
    }

    private func detectAndTrimTransparentShadowMargin(_ pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w > 40, h > 28 else { return }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        // Use alphaThreshold = 64 so transparent/soft-shadow outer margins (`alpha == 0..60`) are cleanly trimmed,
        // while semi-transparent vibrancy menus (`alpha ~ 170..230`) are never falsely cropped!
        let alphaThreshold: UInt8 = 64
        let midY = h / 2
        let midX = w / 2

        func alphaAt(_ x: Int, _ y: Int) -> UInt8 {
            ptr[y * bpr + x * 4 + 3]
        }

        var leftPx = 0
        while leftPx < w / 3 && alphaAt(leftPx, midY) < alphaThreshold { leftPx += 1 }
        var rightPx = 0
        while rightPx < w / 3 && alphaAt(w - 1 - rightPx, midY) < alphaThreshold { rightPx += 1 }
        var topPx = 0
        while topPx < h / 3 && alphaAt(midX, topPx) < alphaThreshold { topPx += 1 }
        var bottomPx = 0
        while bottomPx < h / 3 && alphaAt(midX, h - 1 - bottomPx) < alphaThreshold { bottomPx += 1 }

        // If there is NO custom outer shadow margin (`< 4px`) AND the interior is translucent (`alpha < 245`),
        // this popover uses macOS `CABackdropLayer` / `NSVisualEffectView` vibrancy — switch `shouldBeOpaque = true`
        // so ScreenCaptureKit composites an opaque system material backdrop!
        if max(leftPx, rightPx, topPx, bottomPx) < 4 {
            if alphaAt(midX, midY) < 245, let stream = self.stream, let cfg = self.currentConfig {
                if #available(macOS 14.0, *), !cfg.shouldBeOpaque {
                    cfg.shouldBeOpaque = true
                    self.forceNextKeyframe = true
                    self.applyStreamConfiguration(stream, cfg)
                }
            }
            return
        }

        let cropW = (w - leftPx - rightPx) & ~1
        let cropH = (h - topPx - bottomPx) & ~1
        guard cropW >= 40, cropH >= 24 else { return }

        // Compute true buffer-to-logical ratio directly from `w x h` vs `lastTrackedSize` so 1x and 2x monitors both match!
        let scaleX = lastTrackedSize.width > 1 ? (CGFloat(w) / lastTrackedSize.width) : max(1.0, captureScaleFactor)
        let scaleY = lastTrackedSize.height > 1 ? (CGFloat(h) / lastTrackedSize.height) : max(1.0, captureScaleFactor)
        let croppedLogicalW = CGFloat(cropW) / max(1.0, scaleX)
        let croppedLogicalH = CGFloat(cropH) / max(1.0, scaleY)

        self.pixelCropRect = (x: leftPx, y: topPx, w: cropW, h: cropH)
        self.encodedWidth = UInt16(max(2, Int(croppedLogicalW * 2.0) & ~1))
        self.encodedHeight = UInt16(max(2, Int(croppedLogicalH * 2.0) & ~1))
        self.forceNextKeyframe = true

        onContentInsetDetected?(
            targetWindowID,
            CGPoint(x: CGFloat(leftPx) / max(1.0, scaleX), y: CGFloat(topPx) / max(1.0, scaleY)),
            CGSize(width: croppedLogicalW, height: croppedLogicalH)
        )

        let (encW, encH) = normalizedEncodeDimensions(width: cropW, height: cropH, isPopover: true)
        invalidateAllEncoders()
        try? activateEncoder(width: Int32(encW), height: Int32(encH), fps: currentFPS)
    }

    private func cropBGRAPixelBuffer(_ src: CVPixelBuffer, crop: (x: Int, y: Int, w: Int, h: Int)) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA else { return nil }
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)
        guard crop.x + crop.w <= srcW, crop.y + crop.h <= srcH else { return nil }

        let size = CGSize(width: crop.w, height: crop.h)
        if cropPool == nil || cropSize != size {
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: crop.w, kCVPixelBufferHeightKey: crop.h,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &cropPool) == kCVReturnSuccess else { return nil }
            cropSize = size
        }
        var buffer: CVPixelBuffer?
        guard let cropPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, cropPool, &buffer) == kCVReturnSuccess,
              let dst = buffer else { return nil }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }

        let srcBPR = CVPixelBufferGetBytesPerRow(src)
        let dstBPR = CVPixelBufferGetBytesPerRow(dst)
        let rowBytes = crop.w * 4
        for row in 0..<crop.h {
            let srcPtr = srcBase.advanced(by: (crop.y + row) * srcBPR + crop.x * 4)
            let dstPtr = dstBase.advanced(by: row * dstBPR)
            memcpy(dstPtr, srcPtr, rowBytes)
        }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    private static let sRGBColorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB)

    private static func applyCanonicalSRGBStreamConfig(_ config: SCStreamConfiguration, isBGRA: Bool) {
        config.colorSpaceName = CGColorSpace.sRGB
        if !isBGRA {
            config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
    }

    private static func tagBufferWithCanonicalSRGB(_ pixelBuffer: CVPixelBuffer) {
        let isBGRA = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        if isBGRA {
            if let cs = sRGBColorSpace {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
            }
        } else {
            CVBufferSetAttachment(
                pixelBuffer,
                kCVImageBufferYCbCrMatrixKey,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                .shouldPropagate
            )
        }
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, refinementSequence: UInt64? = nil) {
        guard !streamPaused, let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        var annexB = Data()
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer)
        let isHEVC = formatDesc.map { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC } ?? false

        // Prepend VPS/SPS/PPS (HEVC) or SPS/PPS (H.264) on keyframes so any freshly connected client can decode immediately.
        if isKeyframe, let formatDesc {
            var paramCount: Int = 0
            if isHEVC {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &paramCount,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        formatDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        annexB.append(contentsOf: startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &paramCount,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        formatDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        annexB.append(contentsOf: startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            }
        }

        // Convert AVCC/HVCC length-prefixed NALUs into Annex-B stream.
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let dataPointer else { return }

        annexB.reserveCapacity(annexB.count + totalLength + 32)
        var offset = 0
        while offset + 4 <= totalLength {
            var naluLenBE: UInt32 = 0
            memcpy(&naluLenBE, dataPointer.advanced(by: offset), 4)
            let naluLen = Int(UInt32(bigEndian: naluLenBE))
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLength else { break }
            annexB.append(contentsOf: startCode)
            dataPointer.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: naluLen) { u8Ptr in
                annexB.append(u8Ptr, count: naluLen)
            }
            offset += naluLen
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let encodeDoneEpochUS = UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000.0))
        let matchedCaptureEpochUS = consumeCaptureTimestamp(for: pts)
        let ptsUS = matchedCaptureEpochUS ?? nextMonotonicEpochUS()
        if let captureEpochUS = matchedCaptureEpochUS, encodeDoneEpochUS >= captureEpochUS {
            let encodeMs = Double(encodeDoneEpochUS - captureEpochUS) / 1000.0
            if encodeMs < 5000.0 {
                let nowUptime = ProcessInfo.processInfo.systemUptime
                if latencyWindowStart == 0 { latencyWindowStart = nowUptime }
                if encodeLatencySamplesMs.count < 512 {
                    encodeLatencySamplesMs.append(encodeMs)
                }
                if nowUptime - latencyWindowStart >= 5.0, !encodeLatencySamplesMs.isEmpty {
                    let sorted = encodeLatencySamplesMs.sorted()
                    let p50 = Self.percentileMs(sorted, pct: 50)
                    let p95 = Self.percentileMs(sorted, pct: 95)
                    let codecLabel = isHEVC ? "HEVC" : "H.264"
                    OpenUULogger.shared.info(
                        "LATENCY",
                        "host_encode win=\(targetWindowID) codec=\(codecLabel) tier=\(networkTier.rawValue) frames=\(sorted.count) encode_p50_ms=\(String(format: "%.2f", p50)) encode_p95_ms=\(String(format: "%.2f", p95))"
                    )
                    encodeLatencySamplesMs.removeAll(keepingCapacity: true)
                    latencyWindowStart = nowUptime
                }
            }
        }
        let flags: UInt8 = isKeyframe ? 0x01 : 0x00
        let wireCodec: UInt8 = isHEVC ? 2 : 1
        if isKeyframe, coalesceKeyframes {
            keyframePolicy.encodedIDR(bytes: annexB.count, at: ProcessInfo.processInfo.systemUptime)
            pendingKeyframe?.cancel()
            pendingKeyframe = nil
        }
        if networkTier != .lan, !isFloatingPopover, let formatDesc {
            let path = networkTier == .wanRelay ? "relay" : "wan_direct"
            let now = ProcessInfo.processInfo.systemUptime
            let size = CMVideoFormatDescriptionGetDimensions(formatDesc)
            if isKeyframe {
                let fps = effectiveTargetFPS(baseFPS: currentFPS, encodedPixels: Int(size.width) * Int(size.height))
                let kbps = computeTargetBitrate(width: size.width, height: size.height, fps: fps) / 1000
                OpenUULogger.shared.info("CAPTURE", "\(path) IDR encoded=\(size.width)x\(size.height) fps_cap=\(fps) target_kbps=\(kbps) bytes=\(annexB.count) rtt_ms=\(linkRTTMs) quality=\(clientQuality.mode)")
            }
            if wanStatsStart == 0 { wanStatsStart = now }
            wanStatsFrames += 1
            wanStatsBytes += annexB.count
            if isKeyframe { wanStatsIDRs += 1 }
            let duration = now - wanStatsStart
            if duration >= 5 {
                let fps = Int((Double(wanStatsFrames) / duration).rounded())
                let kbps = Int(Double(wanStatsBytes) * 0.008 / duration)
                let cap = effectiveTargetFPS(baseFPS: currentFPS, encodedPixels: Int(size.width) * Int(size.height))
                let target = computeTargetBitrate(width: size.width, height: size.height, fps: cap) / 1000
                let budgetField = networkTier == .wanRelay ? "relay_cap_kbps" : "direct_cap_kbps"
                OpenUULogger.shared.info("CAPTURE", "\(path) encoded=\(size.width)x\(size.height) fps=\(fps) kbps=\(kbps) idr_count=\(wanStatsIDRs) interval_ms=\(Int(duration * 1000)) quality=\(clientQuality.mode) fps_cap=\(cap) target_kbps=\(target) \(budgetField)=\(activeTransportBudget?.maxBitrateKbps ?? 0) rtt_ms=\(linkRTTMs) congestion=\(congestionLevel)")
                wanStatsStart = now
                wanStatsFrames = 0
                wanStatsBytes = 0
                wanStatsIDRs = 0
            }
        }
        onEncodedFrame?(wireCodec, flags, targetWindowID, ptsUS, encodedWidth, encodedHeight, annexB)

        if let seq = refinementSequence, !isKeyframe {
            let frameInterval = currentConfig?.minimumFrameInterval.seconds ?? 0
            if idleRefinementDelay(frameInterval: frameInterval) != nil,
               idleRefinement.shouldScheduleNextPass(for: seq, encodedBytes: annexB.count) {
                scheduleIdleRefinementPass(
                    sequence: seq,
                    delay: IdleRefinementState.followUpDelay(frameInterval: frameInterval)
                )
            }
        }
    }
}
