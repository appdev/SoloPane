// Run from apps/macos on a Mac. No screen permission or Rust library is needed.
// swiftc -swift-version 6 Sources/OpenUUApp/Host/{ScreenCaptureEngine,PrivacyScreenManager}.swift \
//   Sources/OpenUUApp/Shared/{OpenUULogger,Localization,SessionLink}.swift Sources/OpenUUApp/Shared/L10n/*.swift \
//   Tests/RelayStreamPolicyTests.swift -o /tmp/openuu-relay-tests && /tmp/openuu-relay-tests
// Optional local VT property roundtrip: /tmp/openuu-relay-tests --video-toolbox

import Foundation
import VideoToolbox

@main
enum RelayStreamPolicyTests {
    static func checkAppIconRefresh() {
        var policy = HostAppIconPolicy()
        precondition(policy.useCompactIcons(on: nil))
        precondition(policy.useCompactIcons(on: .wanRelay))
        for tier in [StreamNetworkTier.lan, .wanDirect] {
            precondition(!policy.useCompactIcons(on: tier))
            precondition(!policy.takeUpgrade(session: 1, tier: tier))
            policy.sent(session: 1, compact: true)
            precondition(!policy.takeUpgrade(session: 1, tier: nil))
            precondition(!policy.takeUpgrade(session: 1, tier: .wanRelay))
            precondition(!policy.takeUpgrade(session: 2, tier: tier))
            precondition(policy.takeUpgrade(session: 1, tier: tier))
            precondition(!policy.takeUpgrade(session: 1, tier: tier))
        }
        policy.sent(session: 1, compact: true)
        policy.sent(session: 1, compact: false)
        precondition(!policy.takeUpgrade(session: 1, tier: .lan))
    }

    static func checkBudget() {
        let engine = ScreenCaptureEngine()
        let desktop = CGSize(width: 1920, height: 1080)
        func settings(_ size: CGSize? = nil, baseFPS: Int = 60) -> (Int, Int, Int, Int) {
            let (w, h) = engine.effectiveEncodeDimensions(for: size ?? desktop)
            let fps = engine.effectiveTargetFPS(baseFPS: baseFPS, encodedPixels: w * h)
            let bps = engine.computeTargetBitrate(width: Int32(w), height: Int32(h), fps: fps)
            return (w, h, fps, bps)
        }

        engine.networkTier = .wanRelay
        engine.linkRTTMs = 300
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1600, maxFPS: 25, maxBitrateKbps: 2000)
        precondition(settings() == (1600, 900, 25, 2_000_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1600, maxFPS: 25, maxBitrateKbps: 3200)
        precondition(settings() == (1600, 900, 25, 3_200_000))

        let original = ClientStreamQualityConfig(mode: .high, maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 8500)
        for (edge, fps, kbps, detailFPS) in [
            (960, 18, 750, 18), (1280, 18, 750, 10), (1280, 20, 1100, 12),
            (1280, 22, 1500, 16), (1440, 24, 2050, 17), (1600, 24, 2050, 14),
            (1600, 28, 2700, 18), (1920, 8, 1100, 6), (1920, 10, 1500, 7),
            (1920, 14, 2050, 9), (1920, 28, 2700, 12),
            (1920, 24, 3500, 18), (1920, 30, 4300, 18), (1920, 30, 6000, 30),
            (2560, 36, 6900, 36), (2560, 40, 8000, 40)
        ] {
            engine.relayBudget = RelayStreamBudget(maxLongEdge: edge, maxFPS: fps, maxBitrateKbps: kbps)
            engine.clientQuality = .default
            let height = edge * 9 / 16
            precondition(settings() == (edge, height, fps, min(kbps * 1000, edge * height * 9 / 4)))
            engine.clientQuality = original
            precondition(settings(baseFPS: 45) == (edge, height, detailFPS, kbps * 1000))
            precondition(settings(CGSize(width: 1080, height: 1920)) == (height, edge, detailFPS, kbps * 1000))
            precondition(settings(CGSize(width: 320, height: 180)) == (640, 360, fps, kbps * 1000))
        }
        precondition(settings(baseFPS: 30) == (2560, 1440, 30, 8_000_000))
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 1920, maxFPS: 22, maxBitrateKbps: 4500)
        precondition(settings() == (1920, 1080, 22, 4_500_000))
        engine.clientQuality = ClientStreamQualityConfig(mode: .auto, maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 4500)
        precondition(settings() == (1920, 1080, 30, 4_500_000))
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 1280, maxFPS: 12, maxBitrateKbps: 950)
        precondition(settings() == (1280, 720, 12, 950_000))

        // Detail floors must not override a lower client or transport cap.
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 18, maxBitrateKbps: 750)
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxFPS: 8)
        precondition(settings() == (1280, 720, 8, 750_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 9, maxBitrateKbps: 1100)
        engine.clientQuality = original
        precondition(settings() == (1280, 720, 9, 1_100_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 28, maxBitrateKbps: 2700)
        precondition(settings() == (1280, 720, 18, 2_700_000))
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxBitrateKbps: 1100)
        precondition(settings() == (1280, 720, 12, 1_100_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 4300)
        precondition(settings() == (1920, 1080, 6, 1_100_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 5, maxBitrateKbps: 1100)
        precondition(settings() == (1920, 1080, 5, 1_100_000))

        // During a bandwidth probe, use the new bitrate before the delayed resize.
        var resize = RelayResizePolicy()
        let tiny = RelayStreamBudget(maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)
        let recovered = RelayStreamBudget(maxLongEdge: 1600, maxFPS: 28, maxBitrateKbps: 2700)
        engine.clientQuality = original
        engine.relayBudget = resize.apply(recovered, previous: tiny)
        precondition(settings() == (480, 270, 28, 2_700_000))
        engine.relayBudget = resize.finish()
        precondition(settings() == (1600, 900, 18, 2_700_000))

        // A sharp drop over a cellular relay must override every adaptive preset,
        // including manual quality and a disabled dynamic-resolution option.
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)
        for dynamic in [true, false] {
            engine.dynamicResolutionEnabled = dynamic
            for mode in StreamQualityMode.allCases where mode != .locked {
                engine.clientQuality = ClientStreamQualityConfig(mode: mode)
                precondition(settings() == (480, 270, 6, 100_000))
                let portrait = engine.effectiveEncodeDimensions(for: CGSize(width: 1080, height: 1920))
                precondition(portrait == (270, 480))
            }
        }
        engine.dynamicResolutionEnabled = false
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 960, maxFPS: 15, maxBitrateKbps: 500)
        for mode in StreamQualityMode.allCases where mode != .locked {
            engine.clientQuality = ClientStreamQualityConfig(mode: mode)
            let (w, h, fps, bps) = settings()
            precondition(w == 960 && h == 540 && fps == 15 && bps <= 500_000)
        }
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)
        precondition(settings() == (480, 270, 6, 100_000))
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 800, maxFPS: 18, maxBitrateKbps: 420)
        precondition(settings() == (800, 450, 15, 420_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 0, maxFPS: 0, maxBitrateKbps: 0)
        precondition(engine.relayBudget == nil && settings() == (800, 450, 18, 420_000))

        engine.clientQuality = .default
        engine.dynamicResolutionEnabled = true
        engine.linkRTTMs = 20
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 960, maxFPS: 15, maxBitrateKbps: 500)
        engine.networkTier = .wanDirect
        precondition(settings() == (2560, 1440, 60, 6_500_000))
        engine.clientQuality = original
        precondition(settings() == (2560, 1440, 60, 8_478_720))
        engine.clientQuality = .default
        engine.networkTier = .lan
        precondition(settings() == (3200, 1800, 60, 16_000_000))
    }

    static func checkOriginalRamp() {
        let engine = ScreenCaptureEngine()
        engine.networkTier = .wanRelay
        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        let desktop = CGSize(width: 1920, height: 1080)
        var resize = RelayResizePolicy()
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 20, maxBitrateKbps: 1100)
        for kbps in [1200, 2600, 4900] {
            let ramp = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 30, maxBitrateKbps: kbps)!
            engine.relayBudget = resize.apply(ramp, previous: engine.relayBudget)
            precondition(engine.relayBudget == ramp && resize.pending == nil)
            for (ms, fps): (UInt32, Int) in [(55, 24), (159, 24), (160, 20), (239, 20), (249, 20), (250, 18), (269, 18), (620, 18)] {
                engine.linkRTTMs = ms
                for scale: CGFloat in [1, 2] {
                    engine.captureScaleFactor = scale
                    let (w, h) = engine.effectiveEncodeDimensions(for: desktop)
                    precondition((w, h) == (scale == 1 ? (1920, 1080) : (2560, 1440)))
                    precondition(engine.effectiveEncodeDimensions(for: CGSize(width: 2560, height: 1440)) == (2560, 1440))
                    precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: w * h) == fps)
                    let bps = engine.computeTargetBitrate(width: Int32(w), height: Int32(h), fps: fps)
                    precondition(bps == min(kbps * 1000, scale == 1 ? 4_354_560 : 4_900_000))
                    precondition(engine.idleRefinementDelay(frameInterval: 1 / Double(fps)) == 0.180)
                }
            }
        }
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 1280, maxFPS: 8, maxBitrateKbps: 850)
        precondition(engine.effectiveEncodeDimensions(for: desktop) == (1280, 720))
        precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: 1280 * 720) == 8)
        precondition(engine.computeTargetBitrate(width: 1280, height: 720, fps: 8) == 850_000)
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 320, maxFPS: 4, maxBitrateKbps: 95)
        precondition(engine.effectiveEncodeDimensions(for: desktop) == (320, 180))
        precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: 320 * 180) == 4)
        precondition(engine.computeTargetBitrate(width: 320, height: 180, fps: 4) == 95_000)
        engine.clientQuality = ClientStreamQualityConfig(mode: .locked)
        precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: 2560 * 1440) == 16)
        engine.clientQuality = .default
        precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: 2560 * 1440) == 30)
        // An actual congestion cut must still limit Original immediately.
        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        let weak = RelayStreamBudget(maxLongEdge: 960, maxFPS: 15, maxBitrateKbps: 500)
        engine.relayBudget = resize.apply(weak, previous: engine.relayBudget)
        precondition(engine.effectiveEncodeDimensions(for: desktop) == (960, 540))
        precondition(engine.computeTargetBitrate(width: 960, height: 540, fps: 15) == 500_000)
    }

    static func checkRelayDesktop() {
        let engine = ScreenCaptureEngine()
        engine.networkTier = .wanRelay
        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        for ms: UInt32 in [239, 269] {
            engine.linkRTTMs = ms
            engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 8, maxBitrateKbps: 1100)
            let (w, h) = engine.effectiveEncodeDimensions(for: CGSize(width: 1920, height: 1080))
            precondition((w, h) == (1920, 1080))
            let fps = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: w * h)
            precondition(fps == 6)
            precondition(engine.idleRefinementDelay(frameInterval: 1 / Double(fps)) == 0.250)
            engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 28, maxBitrateKbps: 2700)
            precondition(engine.idleRefinementDelay(frameInterval: 1 / 12) == 0.180)
            engine.relayBudget = RelayStreamBudget(maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)
            precondition(engine.idleRefinementDelay(frameInterval: 1 / 6) == nil)
        }
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 8, maxBitrateKbps: 1100)
        engine.clientQuality = .default
        precondition(engine.idleRefinementDelay(frameInterval: 1 / 8) == nil)
        engine.clientQuality = ClientStreamQualityConfig(mode: .locked)
        precondition(engine.idleRefinementDelay(frameInterval: 1 / 6) == nil)
    }

    static func checkLockedOriginal() {
        precondition(StreamQualityMode.allCases.map(\.rawValue) == [0, 1, 5, 2, 3, 4])
        let engine = ScreenCaptureEngine()
        let desktop = CGSize(width: 2560, height: 1440)
        let locked = ClientStreamQualityConfig(mode: .locked, maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 8500)
        engine.clientQuality = locked
        for tier: StreamNetworkTier in [.wanRelay, .wanDirect, .lan, .wanDirect, .wanRelay] {
            engine.networkTier = tier
            engine.linkRTTMs = 410
            precondition(engine.effectiveEncodeDimensions(for: desktop) == (2560, 1440))
            for dynamic in [true, false] {
                engine.dynamicResolutionEnabled = dynamic
                for (kbps, fps) in [(5_000, 16), (1_100, 3), (100, 1), (750, 2), (5_000, 16)] {
                    engine.relayBudget = RelayStreamBudget(maxLongEdge: 480, maxFPS: 25, maxBitrateKbps: kbps)
                    let (w, h) = engine.effectiveEncodeDimensions(for: desktop)
                    precondition((w, h) == (2560, 1440))
                    precondition(engine.effectiveEncodeDimensions(for: CGSize(width: 1080, height: 1920)) == (1440, 2560))
                    precondition(engine.effectiveEncodeDimensions(for: CGSize(width: 320, height: 180)) == (640, 360))
                    if tier != .lan {
                        let expected = tier == .wanDirect ? 20 : fps
                        precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: w * h) == expected)
                        precondition(engine.computeTargetBitrate(width: Int32(w), height: Int32(h), fps: expected) == kbps * 1000)
                    }
                }
            }
        }
        engine.clientQuality = ClientStreamQualityConfig(mode: .locked, maxLongEdge: 1920, maxFPS: 4)
        precondition(engine.effectiveEncodeDimensions(for: desktop) == (1920, 1080))
        precondition(engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: 1920 * 1080) == 4)

        // Under WAN Direct CC budgets, Locked caps pixels with hysteresis so 4K Retina IDRs
        // shrink under tight BWE and don't oscillate across adjacent BWE tiers.
        engine.networkTier = .wanDirect
        engine.clientQuality = ClientStreamQualityConfig(mode: .locked)
        let retina4k = CGSize(width: 1908, height: 982) // 2x Retina -> 3816x1964
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 1_000, cc: true)
        precondition(engine.effectiveEncodeDimensions(for: retina4k) == (1920, 988))
        // Oscillating 1000 <-> 2000 kbps stays pinned at 1920 (requires >= 3000 kbps to step up).
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 2_000, cc: true)
        precondition(engine.effectiveEncodeDimensions(for: retina4k) == (1920, 988))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 3_000, cc: true)
        precondition(engine.effectiveEncodeDimensions(for: retina4k) == (2560, 1318))
        // Oscillating 3000 <-> 5000 kbps stays pinned at 2560 (requires >= 6000 kbps to step up to 4K).
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 5_000, cc: true)
        precondition(engine.effectiveEncodeDimensions(for: retina4k) == (2560, 1318))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 6_000, cc: true)
        precondition(engine.effectiveEncodeDimensions(for: retina4k) == (3816, 1964))
        // Dropping back to 1500 kbps steps down immediately.
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 1_500, cc: true)
        precondition(engine.effectiveEncodeDimensions(for: retina4k) == (1920, 988))
        engine.networkTier = .wanRelay
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 480, maxFPS: 25, maxBitrateKbps: 5_000)

        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        precondition(engine.effectiveEncodeDimensions(for: desktop) == (480, 270))
    }

    static func checkRecovery() {
        let generation = HostCaptureGeneration()
        let first = generation.advance()
        var delivered = [Int]()
        func emit(_ generationID: UInt64, _ frame: Int) {
            generation.sendIfCurrent(generationID) { delivered.append(frame) }
        }
        emit(first, 1)
        let second = generation.advance() // replacement without a disconnect
        emit(first, 2) // delayed callback from the old encoder
        emit(second, 3)
        generation.advance() // disconnect
        emit(second, 4)
        precondition(delivered == [1, 3])

        var recovery = WANKeyframePolicy()
        precondition(recovery.wait(at: 0, rttMs: 300) == 0)
        recovery.submitted(at: 1)
        precondition(recovery.wait(at: 1.25, rttMs: 300) == 0.25)
        precondition(recovery.wait(at: 1.5, rttMs: 300) == 0)
        precondition(recovery.wait(at: 1, rttMs: 2_000) <= 0.9)
        precondition(recovery.wait(at: 2, rttMs: 2_000) == 0)

        recovery.submitted(at: 3)
        precondition(recovery.wait(at: 3.189, rttMs: 410) > 0.40)
        precondition(recovery.wait(at: 3.62, rttMs: 410) == 0)

        // Bandwidth-based IDR spacing: 117,452 bytes at 1 Mbps -> ~0.94s wire flight, ~1.88s min interval.
        recovery.encodedIDR(bytes: 117_452, at: 10.0)
        precondition(recovery.inFlightRemaining(at: 10.5, budgetBps: 1_000_000) > 0.40)
        precondition(recovery.inFlightRemaining(at: 10.95, budgetBps: 1_000_000) == 0)
        precondition(recovery.wait(at: 10.6, rttMs: 50, budgetBps: 1_000_000) > 1.25)
        precondition(recovery.wait(at: 11.9, rttMs: 50, budgetBps: 1_000_000) == 0)
        // High budget (6 Mbps) falls back to RTT-based base interval (~0.40s).
        precondition(recovery.wait(at: 10.45, rttMs: 50, budgetBps: 6_000_000) == 0)

        var policy = RelayResizePolicy()
        let low = RelayStreamBudget(maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)!
        let mid = RelayStreamBudget(maxLongEdge: 960, maxFPS: 15, maxBitrateKbps: 500)!
        let high = RelayStreamBudget(maxLongEdge: 1600, maxFPS: 25, maxBitrateKbps: 3200)!
        precondition(policy.apply(mid, previous: nil) == mid)
        precondition(policy.apply(low, previous: mid) == low)
        let cc = RelayStreamBudget(maxLongEdge: 960, maxFPS: 30, maxBitrateKbps: 900, cc: true)
        precondition(policy.apply(cc, previous: low)?.cc == true)
        let interim = policy.apply(mid, previous: low)
        precondition(interim == RelayStreamBudget(maxLongEdge: 480, maxFPS: 15, maxBitrateKbps: 500))
        precondition(policy.apply(high, previous: interim)?.maxLongEdge == 480)
        precondition(policy.finish() == high && policy.pending == nil)
        precondition(policy.apply(high, previous: low)?.maxLongEdge == 480)
        precondition(policy.apply(low, previous: low) == low && policy.finish() == nil)
        _ = policy.apply(high, previous: mid)
        precondition(policy.apply(nil, previous: mid) == nil && policy.finish() == nil)

        // Multi-pass post-motion residual refinement state machine
        var refine = IdleRefinementState()
        precondition(refine.passesRemaining == 0)
        let seq1 = refine.armForFreshFrame()
        precondition(refine.passesRemaining == IdleRefinementState.maxPasses)
        precondition(IdleRefinementState.followUpDelay(frameInterval: 1.0 / 60.0) == 0.040)
        precondition(IdleRefinementState.followUpDelay(frameInterval: 1.0 / 8.0) == 0.125)

        // First two passes emit > 512 B residual deltas -> continue scheduling
        precondition(refine.takePass(for: seq1) && refine.passesRemaining == 5)
        precondition(refine.shouldScheduleNextPass(for: seq1, encodedBytes: 6400))
        precondition(refine.takePass(for: seq1) && refine.passesRemaining == 4)
        precondition(refine.shouldScheduleNextPass(for: seq1, encodedBytes: 1800))

        // Third pass drops below 512 B -> converged early, stop scheduling remaining passes
        precondition(refine.takePass(for: seq1) && refine.passesRemaining == 3)
        precondition(!refine.shouldScheduleNextPass(for: seq1, encodedBytes: 320))
        precondition(refine.passesRemaining == 0 && !refine.takePass(for: seq1))

        // Fresh live frame invalidates any in-flight VT callback from an older refinement sequence
        let seq2 = refine.armForFreshFrame()
        precondition(seq2 != seq1)
        precondition(refine.takePass(for: seq2))
        let seq3 = refine.armForFreshFrame()
        precondition(!refine.takePass(for: seq2))
        precondition(!refine.shouldScheduleNextPass(for: seq2, encodedBytes: 4096))
        // Exhausting all 6 passes stops cleanly even if residuals stay >= 512 B
        for remaining in (0..<IdleRefinementState.maxPasses).reversed() {
            precondition(refine.takePass(for: seq3))
            let hasMore = refine.shouldScheduleNextPass(for: seq3, encodedBytes: 2048)
            precondition(hasMore == (remaining > 0))
        }
        precondition(!refine.takePass(for: seq3))
    }

    static func checkDirectPath() {
        precondition(StreamNetworkTier.wanDirect.audioBitrate() == 96_000)
        for kbps in [1100, 500, 300, 175, 100, 300, 301, 500, 1500, 0] {
            let budget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 20, maxBitrateKbps: kbps)
            precondition(StreamNetworkTier.lan.audioBitrate(videoBudget: budget) == 128_000)
            precondition(StreamNetworkTier.wanRelay.audioBitrate(videoBudget: budget) == 64_000)
            let direct = StreamNetworkTier.wanDirect.audioBitrate(videoBudget: budget)
            precondition(direct == ((1...300).contains(kbps) ? 64_000 : 96_000))
        }

        // Every threshold must be observed, including FPS-only and
        // bitrate-only changes. RTT dithering must not flip the encoder.
        for ms: UInt32 in 0...220 {
            let p = DirectRTTProfile.resolve(ms)
            precondition(p.maxLongEdge == (ms >= 140 ? 1280 : ms >= 65 ? 1600 : 2560))
            precondition(p.maxFPS == (ms >= 95 ? 30 : ms >= 65 ? 45 : 60))
            precondition((p == .reducedBitrate) == (ms >= 160))
        }
        for p in DirectRTTProfile.allCases where p != .fast {
            let threshold = p.rawValue
            let before = DirectRTTProfile.resolve(threshold - 1)
            var current = DirectRTTProfile.resolve(threshold, previous: before)
            for ms in [threshold - 10, threshold + 5, threshold - 1, threshold - 12] {
                current = DirectRTTProfile.resolve(ms, previous: current)
                precondition(current == p)
            }
            precondition(DirectRTTProfile.resolve(threshold - 13, previous: current) == before)
        }

        let engine = ScreenCaptureEngine()
        let desktop = CGSize(width: 2560, height: 1440)
        func limits() -> (Int, Int, Int, Int) {
            let (w, h) = engine.effectiveEncodeDimensions(for: desktop)
            let fps = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: w * h)
            return (w, h, fps, engine.computeTargetBitrate(width: Int32(w), height: Int32(h), fps: fps))
        }
        let weak = RelayStreamBudget(maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)!
        engine.networkTier = .wanRelay
        engine.relayBudget = weak
        engine.networkTier = .wanDirect
        precondition(engine.relayBudget == nil)
        // Actual Android auto ceilings for short and moderate RTT.
        let fast = ClientStreamQualityConfig(mode: .auto, maxLongEdge: 1920, maxFPS: 40, maxBitrateKbps: 4000)
        engine.clientQuality = fast
        engine.linkRTTMs = 35
        precondition(limits() == (1920, 1080, 40, 3_265_920))
        engine.clientQuality = ClientStreamQualityConfig(mode: .auto, maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 3000)
        engine.linkRTTMs = 81
        precondition(limits() == (1600, 900, 30, 1_890_000))
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 18, maxBitrateKbps: 1100)
        precondition(limits() == (1280, 720, 20, 1_100_000))
        engine.linkRTTMs = 55
        engine.clientQuality = fast
        precondition(limits() == (1280, 720, 20, 1_100_000))
        precondition(engine.effectiveTargetFPS(baseFPS: 15, encodedPixels: 1280 * 720) == 15)
        engine.relayBudget = weak
        precondition(engine.effectiveTargetFPS(baseFPS: 15, encodedPixels: 480 * 270) == 15)
        for dynamic in [true, false] {
            engine.dynamicResolutionEnabled = dynamic
            for mode in StreamQualityMode.allCases where mode != .locked {
                engine.clientQuality = ClientStreamQualityConfig(mode: mode)
                precondition(limits() == (480, 270, 20, 100_000))
            }
        }
        engine.dynamicResolutionEnabled = true
        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 8500)
        // A loose transport cap is not a request to raise the direct bitrate.
        // The engine's own target is still 60 fps here, so bitrate follows that cadence.
        precondition(limits() == (2560, 1440, 45, 8_478_720))
        for (width, kbps) in [(960, 500), (1280, 750), (1280, 1100), (1600, 2050), (1920, 2700)] {
            engine.relayBudget = RelayStreamBudget(maxLongEdge: width, maxFPS: 30, maxBitrateKbps: kbps)
            precondition(limits() == (width, width * 9 / 16, 20, kbps * 1000))
        }
        engine.linkRTTMs = 410
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1280, maxFPS: 10, maxBitrateKbps: 1100)
        precondition(limits() == (1280, 720, 20, 1_100_000))
        engine.clientQuality = ClientStreamQualityConfig(mode: .locked, maxFPS: 4)
        precondition(limits().2 == 4)
        engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxFPS: 7, maxBitrateKbps: 650)
        precondition(limits() == (1280, 720, 7, 650_000))
        engine.linkRTTMs = 55
        engine.clientQuality = fast
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 0, maxFPS: 0, maxBitrateKbps: 0)
        precondition(limits() == (1920, 1080, 40, 3_265_920))
        engine.relayBudget = weak
        engine.networkTier = .lan
        precondition(engine.relayBudget == nil && limits() == (1920, 1080, 40, 4_000_000))
    }

    // Optional check against the local encoder. No screen or window data.
    /// The native size needs a hardware encoder, so a software one must not pass for it.
    static func checkHardwareDetection() {
        for hardware in [true, false] {
            var session: VTCompressionSession?
            let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: hardware] as CFDictionary
            let status = VTCompressionSessionCreate(
                allocator: nil, width: 3840, height: 2160, codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil,
                refcon: nil, compressionSessionOut: &session
            )
            guard status == noErr, let session else {
                print("No 4K H.264 encoder with hardware=\(hardware), status=\(status)")
                continue
            }
            precondition(ScreenCaptureEngine.reportsHardwareEncoder(session) == hardware)
            VTCompressionSessionInvalidate(session)
        }
    }

    static func checkVideoToolbox() {
        let engine = ScreenCaptureEngine()
        engine.networkTier = .wanRelay
        let weak = RelayStreamBudget(maxLongEdge: 480, maxFPS: 6, maxBitrateKbps: 100)!
        let fast = RelayStreamBudget(maxLongEdge: 960, maxFPS: 15, maxBitrateKbps: 500)!
        var tested = 0
        for codec in [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC] {
            var encoder: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: 480, height: 270, codecType: codec,
                encoderSpecification: nil, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil,
                refcon: nil, compressionSessionOut: &encoder
            )
            guard status == noErr, let encoder else {
                print("VideoToolbox unavailable for codec=\(codec), status=\(status)")
                continue
            }
            defer { VTCompressionSessionInvalidate(encoder) }
            func get(_ property: CFString, from session: VTCompressionSession? = nil) -> CFTypeRef? {
                var value: Unmanaged<CFTypeRef>?
                let result = withUnsafeMutablePointer(to: &value) { pointer in
                    VTSessionCopyProperty(session ?? encoder, key: property, allocator: nil, valueOut: pointer)
                }
                precondition(result == noErr)
                return value?.takeRetainedValue()
            }
            engine.networkTier = .wanRelay
            engine.clientQuality = .default
            for budget in [fast, weak, fast, weak] {
                engine.relayBudget = budget
                engine.applyDynamicBitrateProperties(session: encoder, width: 480, height: 270, fps: budget.maxFPS)
                precondition(get(kVTCompressionPropertyKey_ExpectedFrameRate) as? Int == budget.maxFPS)
                precondition(get(kVTCompressionPropertyKey_AverageBitRate) as? Int == budget.maxBitrateKbps * 1000)
                let maxGOP = get(kVTCompressionPropertyKey_MaxKeyFrameInterval) as? Int ?? 0
                precondition(maxGOP >= 100_000, "expected ultra-long GOP, got \(maxGOP)")
                let maxGOPDur = get(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration) as? Double ?? 0
                precondition(maxGOPDur == 0.0, "expected unlimited GOP duration, got \(maxGOPDur)")
                let limits = get(kVTCompressionPropertyKey_DataRateLimits) as? [Int]
                precondition(limits == [budget.maxBitrateKbps * 125, 1])
            }
            engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxBitrateKbps: 2250)
            engine.relayBudget = RelayStreamBudget(maxLongEdge: 480, maxFPS: 28, maxBitrateKbps: 2700)
            engine.applyDynamicBitrateProperties(session: encoder, width: 480, height: 270, fps: 28)
            precondition(get(kVTCompressionPropertyKey_AverageBitRate) as? Int == 2_250_000)
            precondition(get(kVTCompressionPropertyKey_DataRateLimits) as? [Int] == [281_250, 1])
            engine.networkTier = .wanDirect
            engine.clientQuality = .default
            engine.relayBudget = weak
            let directFPS = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: 480 * 270)
            engine.applyDynamicBitrateProperties(session: encoder, width: 480, height: 270, fps: directFPS)
            precondition(get(kVTCompressionPropertyKey_ExpectedFrameRate) as? Int == 20)
            precondition(get(kVTCompressionPropertyKey_AverageBitRate) as? Int == 100_000)
            precondition(get(kVTCompressionPropertyKey_DataRateLimits) as? [Double] == [4096, 0.2, 12_500, 1])
            engine.relayBudget = nil
            engine.applyDynamicBitrateProperties(session: encoder, width: 480, height: 270, fps: 30)
            precondition(get(kVTCompressionPropertyKey_AverageBitRate) as? Int == 1_800_000)

            // Reuse each encoder through a rate change and a return to the initial tier.
            engine.networkTier = .wanRelay
            engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 8500)
            for (width, rates) in [
                (1920, [(8, 1100, 6), (10, 1500, 7), (14, 2050, 9), (24, 3500, 18), (30, 4300, 18), (8, 1100, 6)]),
                (2560, [(36, 6900, 36), (40, 8000, 40), (36, 6900, 36)])
            ] {
                let height = width * 9 / 16
                var hd: VTCompressionSession?
                let result = VTCompressionSessionCreate(
                    allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
                    encoderSpecification: nil, imageBufferAttributes: nil,
                    compressedDataAllocator: nil, outputCallback: nil,
                    refcon: nil, compressionSessionOut: &hd
                )
                guard result == noErr, let hd else { preconditionFailure("VT HD session failed: \(result)") }
                defer { VTCompressionSessionInvalidate(hd) }
                for (cap, kbps, fps) in rates {
                    engine.relayBudget = RelayStreamBudget(maxLongEdge: width, maxFPS: cap, maxBitrateKbps: kbps)
                    let actualFPS = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: width * height)
                    engine.applyDynamicBitrateProperties(session: hd, width: Int32(width), height: Int32(height), fps: actualFPS)
                    precondition(get(kVTCompressionPropertyKey_ExpectedFrameRate, from: hd) as? Int == fps)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == kbps * 1000)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Int] == [kbps * 125, 1])
                }
                engine.linkRTTMs = 269
                for kbps in [1200, 2600, 4900] {
                    engine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 30, maxBitrateKbps: kbps)
                    let fps = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: width * height)
                    let bps = min(kbps * 1000, width == 1920 ? 4_354_560 : 4_900_000)
                    engine.applyDynamicBitrateProperties(session: hd, width: Int32(width), height: Int32(height), fps: fps)
                    precondition(get(kVTCompressionPropertyKey_ExpectedFrameRate, from: hd) as? Int == 18)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == bps)
                    let peak = Int(Double(bps) / 8 * 1.15)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Int] == [peak, 1])
                }
                if width == 2560 {
                    engine.clientQuality = ClientStreamQualityConfig(mode: .high, maxBitrateKbps: 2500)
                    engine.applyDynamicBitrateProperties(session: hd, width: 2560, height: 1440, fps: 18)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == 2_500_000)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Int] == [312_500, 1])
                    engine.clientQuality = ClientStreamQualityConfig(mode: .locked)
                    engine.relayBudget = weak
                    let fps = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: width * height)
                    precondition(fps == 1)
                    engine.applyDynamicBitrateProperties(session: hd, width: 2560, height: 1440, fps: fps)
                    precondition(get(kVTCompressionPropertyKey_ExpectedFrameRate, from: hd) as? Int == 1)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == 100_000)
                }
                if width == 1920 {
                    // Reuse the encoder across the relay-to-direct transition.
                    engine.networkTier = .wanDirect
                    engine.linkRTTMs = 410
                    engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 28, maxBitrateKbps: 2700)
                    let fps = engine.effectiveTargetFPS(baseFPS: 45, encodedPixels: width * height)
                    engine.applyDynamicBitrateProperties(session: hd, width: 1920, height: 1080, fps: fps)
                    precondition(get(kVTCompressionPropertyKey_ExpectedFrameRate, from: hd) as? Int == 20)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == 2_700_000)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Double] == [81_000, 0.2, 337_500, 1])
                    // CC direct drops the 200 ms short window and uses a 1.5x 1 s burst peak.
                    engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 8000, cc: true)
                    engine.clientQuality = ClientStreamQualityConfig(mode: .high)
                    engine.applyDynamicBitrateProperties(session: hd, width: 1920, height: 1080, fps: 30)
                    let ccTarget = engine.computeTargetBitrate(width: 1920, height: 1080, fps: 30)
                    precondition(ccTarget == 6_480_000, "1080p@30fps CC content cap should be 6.48 Mbps, got \(ccTarget)")
                    let ccPeak = Int(Double(ccTarget) / 8.0 * 1.5)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == ccTarget)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Int] == [ccPeak, 1])
                    // WAN background windows restore a capped <=48 KB 200 ms burst limit so unfocused
                    // 5 fps windows cannot emit oversized IDRs that starve the focused window.
                    engine.applyDesktopActivity(.background)
                    engine.applyDynamicBitrateProperties(session: hd, width: 1920, height: 1080, fps: 5)
                    let bgTarget = engine.computeTargetBitrate(width: 1920, height: 1080, fps: 5)
                    let bgPeak = Int(Double(bgTarget) / 8.0 * 1.15)
                    let bgShort = min(bgPeak, 48_000, max(4_096, Int(Double(bgPeak) * 0.24)))
                    precondition(bgShort <= 48_000)
                    precondition(get(kVTCompressionPropertyKey_AverageBitRate, from: hd) as? Int == bgTarget)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Double] == [Double(bgShort), 0.2, Double(bgPeak), 1])
                    // High-budget 4K WAN background window clamps the 200 ms IDR burst strictly at 48 KB.
                    engine.relayBudget = RelayStreamBudget(maxLongEdge: 3840, maxFPS: 60, maxBitrateKbps: 10_000, cc: true)
                    engine.applyDynamicBitrateProperties(session: hd, width: 3436, height: 1902, fps: 5)
                    let bg4kTarget = engine.computeTargetBitrate(width: 3436, height: 1902, fps: 5)
                    let bg4kPeak = Int(Double(bg4kTarget) / 8.0 * 1.15)
                    precondition(get(kVTCompressionPropertyKey_DataRateLimits, from: hd) as? [Double] == [48_000, 0.2, Double(bg4kPeak), 1])
                    engine.applyDesktopActivity(.active)
                    engine.networkTier = .wanRelay
                }
            }
            tested += 1
            let label = codec == kCMVideoCodecType_H264 ? "H.264" : "HEVC"
            print("VideoToolbox \(label) accepted 480x270 6fps 100kbps and live bitrate changes")
        }
        if tested == 0 { exit(1) }
    }

    static func main() {
        checkAppIconRefresh()
        if CommandLine.arguments.contains("--video-toolbox") {
            checkVideoToolbox()
            checkHardwareDetection()
        }
        checkBudget()
        checkOriginalRamp()
        checkRelayDesktop()
        checkLockedOriginal()
        checkDirectPath()
        checkRecovery()
        // Every RTT boundary must produce a change, even if only one limit moves.
        for ms: UInt32 in 0...400 {
            let profile = RelayRTTProfile.resolve(ms)
            precondition(profile.maxLongEdge == (ms >= 260 ? 1280 : ms >= 160 ? 1600 : 1920))
            precondition(profile.maxFPS == (ms >= 250 ? 18 : ms >= 160 ? 22 : ms >= 110 ? 26 : 30))
            precondition(profile.maxAutoBitrate == (
                ms >= 260 ? 1_200_000 : ms >= 180 ? 2_500_000 : ms >= 120 ? 5_000_000 : 9_500_000
            ))
        }

        let initial = RelayRTTProfile.resolve(150)
        let severe = RelayRTTProfile.resolve(300, previous: initial)
        precondition(severe.maxLongEdge == 1280 && severe.maxFPS == 18 && severe.maxAutoBitrate == 1_200_000)
        precondition(RelayRTTProfile.resolve(251, previous: severe) == severe)
        precondition(RelayRTTProfile.resolve(230, previous: severe) == RelayRTTProfile.resolve(230))
        let resized = RelayRTTProfile.resolve(161, previous: initial)
        precondition(resized.maxLongEdge == 1600)
        precondition(RelayRTTProfile.resolve(151, previous: resized) == resized)
        precondition(RelayRTTProfile.resolve(145, previous: resized) == initial)

        var relay = CaptureRateControl(isRelay: true)
        precondition(relay.ramp?.rawValue == 2_000_000 && relay.nextDelayMs == 1_500)
        relay.advance()
        precondition(relay.ramp?.rawValue == 5_000_000 && relay.nextDelayMs == 2_000)
        relay.recordCongestion()
        precondition(relay.level == 1 && relay.ramp == .initial && relay.nextDelayMs == 10_000)
        for _ in 0..<4 { relay.recordCongestion() }
        precondition(relay.level == 3)
        for target in [2, 1, 0] {
            precondition(relay.nextDelayMs == 10_000)
            relay.advance()
            precondition(relay.level == target && relay.ramp == .initial)
        }
        precondition(relay.nextDelayMs == 1_500)
        relay.advance()
        precondition(relay.nextDelayMs == 2_000 && relay.ramp == .intermediate)
        relay.advance()
        precondition(relay.ramp == nil && relay.nextDelayMs == nil)
        relay.recordCongestion()
        relay.advance()
        precondition(relay.level == 0 && relay.nextDelayMs == nil)

        var direct = CaptureRateControl(isRelay: false)
        precondition(direct.ramp == nil && direct.nextDelayMs == nil)
        for _ in 0..<3 { direct.recordCongestion() }
        precondition(direct.level == 2 && direct.nextDelayMs == 8_000)
        direct.advance()
        direct.advance()
        precondition(direct.level == 0 && direct.nextDelayMs == nil)

        // CC=true congestion-control budget applies bitrate as a ceiling across all quality modes:
        // - high/auto keep full WAN direct cadence (60 fps below 65 ms RTT)
        // - locked trades down FPS to preserve native-resolution detail, with a 20 fps floor
        // - idle refinement remains enabled when uncongested so static text converges crisply
        // - locked encodes native Retina pixels up to 3840 when not capped by client maxLongEdge
        let ccEngine = ScreenCaptureEngine()
        ccEngine.networkTier = .wanDirect
        ccEngine.linkRTTMs = 25
        for mode in [StreamQualityMode.high, StreamQualityMode.auto] {
            ccEngine.clientQuality = ClientStreamQualityConfig(mode: mode)
            for kbps in [10_000, 5_000, 3_000, 2_000, 1_000] {
                ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: kbps, cc: true)
                precondition(ccEngine.idleRefinementDelay(frameInterval: 1.0 / 45.0) == 0.180)
                let ccFPS = ccEngine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 2560 * 1440)
                precondition(ccFPS == 60, "mode=\(mode) kbps=\(kbps): cc=true must keep full WAN direct cadence 60, got \(ccFPS)")
                let ccBps = ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: ccFPS)
                precondition(ccBps <= kbps * 1000, "mode=\(mode) kbps=\(kbps): cc=true must cap bitrate, got \(ccBps)")
            }
        }
        // High and Auto modes under cc=true follow the BWE budget directly, capped only by
        // the content-based ceiling (pixels * 5.0 * fpsFactor, max 30 Mbps).
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .high)
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 20_000, cc: true)
        let highCCBps = ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: 60)
        precondition(highCCBps == 18_432_000, "expected 1440p@60fps cc target 18.432 Mbps (content cap), got \(highCCBps)")
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 6_000, cc: true)
        precondition(ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: 45) == 6_000_000)
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .auto)
        precondition(ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: 45) == 6_000_000)
        // Small windows keep a sensible content cap rather than inflating to 10 Mbps.
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 10_000, cc: true)
        precondition(ccEngine.computeTargetBitrate(width: 800, height: 600, fps: 30) == 1_500_000)
        // Explicit lower presets keep their preset ceilings even when CC budget is higher.
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .balanced)
        precondition(ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: 45) <= 3_600_000)

        // Locked mode under cc=true encodes native Retina pixels up to 3840, keeps >= 20 fps floor,
        // enables idle refinement, and spends the full BWE/client budget rather than 1.0 bit/pixel.
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .locked, maxLongEdge: 3840, maxFPS: 60, maxBitrateKbps: 8500)
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 10_000, cc: true)
        precondition(ccEngine.effectiveEncodeDimensions(for: CGSize(width: 1399, height: 747)) == (2798, 1494))
        precondition(ccEngine.effectiveEncodeDimensions(for: CGSize(width: 1920, height: 1080)) == (3840, 2160))
        precondition(ccEngine.idleRefinementDelay(frameInterval: 1.0 / 25.0) == 0.180)
        let locked1440FPS = ccEngine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 2560 * 1440)
        precondition(locked1440FPS == 28, "expected locked cc detailFPS 28 at 8.5 Mbps / 1440p, got \(locked1440FPS)")
        let locked1440Bps = ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: locked1440FPS)
        precondition(locked1440Bps == 8_500_000, "expected locked cc target to use full 8.5 Mbps client cap, got \(locked1440Bps)")
        for kbps in [5_000, 3_000, 2_000, 1_000] {
            ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: kbps, cc: true)
            let ccFPS = ccEngine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 2560 * 1440)
            precondition(ccFPS == 20, "locked kbps=\(kbps): cc=true must enforce 20 fps floor, got \(ccFPS)")
            precondition(ccEngine.idleRefinementDelay(frameInterval: 1.0 / Double(ccFPS)) == 0.180)
            let ccBps = ccEngine.computeTargetBitrate(width: 2560, height: 1440, fps: ccFPS)
            precondition(ccBps == kbps * 1000, "locked kbps=\(kbps): cc=true must spend full budget, got \(ccBps)")
        }
        // With the raised 30 Mbps client cap, 1440p reaches 60 fps and 4K spends the budget on ~45 fps.
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .locked, maxLongEdge: 3840, maxFPS: 60, maxBitrateKbps: 30_000)
        for (kbps, width, height, expectedFPS, expectedBps) in [
            (20_000, 2560, 1440, 60, 18_432_000), (30_000, 3840, 2160, 45, 30_000_000)
        ] {
            ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: kbps, cc: true)
            let fps = ccEngine.effectiveTargetFPS(baseFPS: 60, encodedPixels: width * height)
            precondition(fps == expectedFPS, "locked \(width)x\(height): expected \(expectedFPS) fps, got \(fps)")
            let bps = ccEngine.computeTargetBitrate(width: Int32(width), height: Int32(height), fps: fps)
            precondition(bps == expectedBps, "locked \(width)x\(height): expected \(expectedBps) bps, got \(bps)")
        }

        var gate = NativeDetailGate()
        gate.update(kbps: 20_000, now: 0)
        precondition(!gate.isOpen(at: 4.9) && gate.isOpen(at: 5) && gate.remaining(at: 2) == 3)
        // Stays open between the two thresholds and closes as soon as it falls below the lower one.
        gate.update(kbps: 15_000, now: 6)
        precondition(gate.isOpen(at: 6))
        gate.update(kbps: 12_000, now: 7)
        precondition(!gate.isOpen(at: 7) && gate.remaining(at: 7) == nil)
        // A dip before the hold time is over starts it again.
        gate.update(kbps: 25_000, now: 8)
        gate.update(kbps: 15_000, now: 12)
        gate.update(kbps: 20_000, now: 12.5)
        precondition(!gate.isOpen(at: 17) && gate.isOpen(at: 17.5))

        // High goes from 2560 to native once the gate opens. A viewer cap or another mode still wins.
        let desktop4k = CGSize(width: 1920, height: 1080)
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .high)
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 12_000, cc: true)
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 20_000, cc: true)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))
        ccEngine.nativeDetail.update(kbps: 20_000, now: ProcessInfo.processInfo.systemUptime + 6)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (3840, 2160))
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .high, maxLongEdge: 2560)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .auto)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))
        ccEngine.clientQuality = ClientStreamQualityConfig(mode: .high)
        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 12_000, cc: true)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))
        // A menu or a second window shrinks this window's share. The link is as fast as before.
        func share(_ kbps: Int, of total: Int) -> RelayStreamBudget? {
            RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: kbps, totalBitrateKbps: total, cc: true)
        }
        ccEngine.relayBudget = share(20_000, of: 20_000)
        ccEngine.nativeDetail.update(kbps: 20_000, now: ProcessInfo.processInfo.systemUptime + 6)
        ccEngine.relayBudget = share(5_000, of: 20_000)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (3840, 2160))
        ccEngine.relayBudget = share(5_000, of: 13_000)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))
        // Leaving the direct link drops the budget, so the gate has to start over.
        ccEngine.nativeDetail.update(kbps: 20_000, now: 0)
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (3840, 2160))
        ccEngine.networkTier = .wanRelay
        ccEngine.networkTier = .wanDirect
        precondition(ccEngine.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))

        ccEngine.relayBudget = RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 5_000, cc: true)
        ccEngine.networkTier = .lan
        let lanBps = ccEngine.computeTargetBitrate(width: 1920, height: 1080, fps: 60)
        precondition(lanBps > 5_000_000, "LAN tier must continue to ignore CC budget: got \(lanBps)")

        // LAN goes to the native size right away. A failed encoder settles for the old size, once.
        let native = ScreenCaptureEngine()
        native.networkTier = .lan
        native.clientQuality = ClientStreamQualityConfig(mode: .high)
        precondition(native.effectiveEncodeDimensions(for: desktop4k) == (3840, 2160))
        precondition(!native.leaveNativeSize(longEdge: 3200))
        precondition(native.leaveNativeSize(longEdge: 3840))
        precondition(native.effectiveEncodeDimensions(for: desktop4k) == (3200, 1800))
        precondition(!native.leaveNativeSize(longEdge: 3840))
        native.networkTier = .wanDirect
        native.relayBudget = share(20_000, of: 20_000)
        native.nativeDetail.update(kbps: 20_000, now: ProcessInfo.processInfo.systemUptime + 6)
        precondition(native.effectiveEncodeDimensions(for: desktop4k) == (2560, 1440))
        let lockedNative = ScreenCaptureEngine()
        lockedNative.clientQuality = ClientStreamQualityConfig(mode: .locked)
        precondition(!lockedNative.leaveNativeSize(longEdge: 3840))

        // LAN RTT buckets keep 65/140 boundaries and add 160 so 145 <-> 170 re-evaluates live limits.
        precondition(ScreenCaptureEngine.lanRTTBucket(0) == 0)
        precondition(ScreenCaptureEngine.lanRTTBucket(64) == 0)
        precondition(ScreenCaptureEngine.lanRTTBucket(65) == 1)
        precondition(ScreenCaptureEngine.lanRTTBucket(139) == 1)
        precondition(ScreenCaptureEngine.lanRTTBucket(140) == 2)
        precondition(ScreenCaptureEngine.lanRTTBucket(145) == 2)
        precondition(ScreenCaptureEngine.lanRTTBucket(159) == 2)
        precondition(ScreenCaptureEngine.lanRTTBucket(160) == 3)
        precondition(ScreenCaptureEngine.lanRTTBucket(170) == 3)
        precondition(ScreenCaptureEngine.lanRTTBucket(145) != ScreenCaptureEngine.lanRTTBucket(170))
        precondition(ScreenCaptureEngine.lanRTTBucket(170) != ScreenCaptureEngine.lanRTTBucket(145))

        // Foreground healthy LAN gets 0.28 short-window headroom (1 s cap unchanged),
        // while background, congested, high-RTT LAN, and WAN paths remain at 0.24.
        let lanHeadroom = ScreenCaptureEngine()
        lanHeadroom.networkTier = .lan
        lanHeadroom.linkRTTMs = 4
        let lanBps1080 = lanHeadroom.computeTargetBitrate(width: 1920, height: 1080, fps: 60)
        let lanPeak = Int(Double(lanBps1080) / 8.0 * 1.6)
        let healthyLimits = lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)
        precondition(healthyLimits.count == 2)
        precondition(healthyLimits[0].bytes == Int(Double(lanPeak) * 0.28) && healthyLimits[0].seconds == 0.2)
        precondition(healthyLimits[1].bytes == lanPeak && healthyLimits[1].seconds == 1.0)

        // Boundary around 160 ms (145/159 healthy 0.28 vs 160/170 unhealthy 0.24, and reverse 170 -> 145).
        lanHeadroom.linkRTTMs = 159
        precondition(lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)[0].bytes == Int(Double(lanPeak) * 0.28))
        lanHeadroom.linkRTTMs = 145
        precondition(lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)[0].bytes == Int(Double(lanPeak) * 0.28))
        lanHeadroom.linkRTTMs = 160
        let highRttLanLimits = lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)
        precondition(highRttLanLimits[0].bytes == Int(Double(lanPeak) * 0.24))
        precondition(highRttLanLimits[1].bytes == lanPeak)
        lanHeadroom.linkRTTMs = 170
        precondition(lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)[0].bytes == Int(Double(lanPeak) * 0.24))
        lanHeadroom.linkRTTMs = 145
        precondition(lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)[0].bytes == Int(Double(lanPeak) * 0.28))
        lanHeadroom.linkRTTMs = 4

        // Congested LAN stays at 0.24.
        lanHeadroom.rateControl.recordCongestion()
        let congestedLanLimits = lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)
        precondition(congestedLanLimits[0].bytes == Int(Double(lanPeak) * 0.24))
        precondition(congestedLanLimits[1].bytes == lanPeak)
        lanHeadroom.rateControl.advance()

        // Background LAN stays at 0.24.
        lanHeadroom.applyDesktopActivity(.background)
        let bgLanLimits = lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)
        precondition(bgLanLimits[0].bytes == Int(Double(lanPeak) * 0.24))
        precondition(bgLanLimits[1].bytes == lanPeak)
        lanHeadroom.applyDesktopActivity(.active)

        // Non-CC WAN Direct stays at 0.24.
        lanHeadroom.networkTier = .wanDirect
        let wanLimits = lanHeadroom.computeDataRateLimits(targetBitrate: lanBps1080)
        precondition(wanLimits[0].bytes == Int(Double(lanPeak) * 0.24))
        precondition(wanLimits[1].bytes == lanPeak)

        print("macOS relay stream policy tests passed")
    }
}
