import AVFoundation
import Foundation

// Regression test for Issue #53:
// Verifies that `VideoDecoderRecoveryState` and `VideoDisplayRenderer`:
// 1. Flush and request an IDR keyframe whenever `requiresFlushToResumeDecoding` or `.failed` occurs;
// 2. Drop in-flight non-keyframe P-frames after a flush so they cannot re-corrupt the hardware decoder;
// 3. Resume immediately (`DisplayImmediately = true`) as soon as the fresh IDR keyframe arrives;
// 4. Proactively request a fresh keyframe on Dock wake / deminiaturize / unocclusion after background idle.

struct EncodedVideoPacket: Sendable {
    let codec: UInt8
    let flags: UInt8
    let windowID: UInt32
    let timestampUS: UInt64
    let width: UInt16
    let height: UInt16
    let data: Data
}

@main
struct VideoDecoderRecoveryTests {
    static func testStateMachineTransitions() {
        var state = VideoDecoderRecoveryState()
        precondition(state.awaitingKeyframeAfterFlush == true)

        // 1. Before the initial IDR arrives, stray P-frames must be dropped and trigger a keyframe request
        let strayP = state.evaluateIncomingFrame(
            isKeyframe: false,
            isFirstScheduledFrame: true,
            rendererFailed: false,
            requiresFlushToResume: false,
            shouldFlushForBacklog: false
        )
        precondition(strayP == .dropAndRequestKeyframe(flushFirst: false))
        precondition(state.awaitingKeyframeAfterFlush == true)

        // 2. First IDR arrives -> enqueued with `displayImmediately = true`, exits awaiting state
        let firstIDR = state.evaluateIncomingFrame(
            isKeyframe: true,
            isFirstScheduledFrame: true,
            rendererFailed: false,
            requiresFlushToResume: false,
            shouldFlushForBacklog: false
        )
        precondition(firstIDR == .enqueue(flushFirst: false, displayImmediately: true))
        precondition(state.awaitingKeyframeAfterFlush == false)

        // 3. Normal healthy P-frames flow smoothly without flushing or forcing immediate display
        let normalP = state.evaluateIncomingFrame(
            isKeyframe: false,
            isFirstScheduledFrame: false,
            rendererFailed: false,
            requiresFlushToResume: false,
            shouldFlushForBacklog: false
        )
        precondition(normalP == .enqueue(flushFirst: false, displayImmediately: false))

        // 4. macOS sets `requiresFlushToResumeDecoding = true` after App Nap / background stall (while status != .failed!)
        //    Incoming P-frame from user click MUST flush the renderer, drop the broken P-frame, and request an IDR!
        let brokenAfterNapP = state.evaluateIncomingFrame(
            isKeyframe: false,
            isFirstScheduledFrame: false,
            rendererFailed: false,
            requiresFlushToResume: true,
            shouldFlushForBacklog: false
        )
        precondition(brokenAfterNapP == .dropAndRequestKeyframe(flushFirst: true))
        precondition(state.awaitingKeyframeAfterFlush == true)

        // 5. Subsequent in-flight P-frames arriving after the flush (where `requiresFlushToResume` is now false again)
        //    MUST STILL be dropped until the requested IDR arrives!
        let inFlightStaleP = state.evaluateIncomingFrame(
            isKeyframe: false,
            isFirstScheduledFrame: false,
            rendererFailed: false,
            requiresFlushToResume: false,
            shouldFlushForBacklog: false
        )
        precondition(inFlightStaleP == .dropAndRequestKeyframe(flushFirst: false))
        precondition(state.awaitingKeyframeAfterFlush == true)

        // 6. Fresh recovery IDR arrives -> enqueued with `displayImmediately = true` so the frozen frame updates at once!
        let recoveryIDR = state.evaluateIncomingFrame(
            isKeyframe: true,
            isFirstScheduledFrame: false,
            rendererFailed: false,
            requiresFlushToResume: false,
            shouldFlushForBacklog: false
        )
        precondition(recoveryIDR == .enqueue(flushFirst: false, displayImmediately: true))
        precondition(state.awaitingKeyframeAfterFlush == false)
    }

    static func testWakeRefreshPolicy() {
        // Unhealthy renderer always flushes + requests keyframe regardless of idle duration
        let brokenWake = VideoDecoderRecoveryState.shouldRequestKeyframeOnWake(
            rendererFailed: false,
            requiresFlushToResume: true,
            lastFrameArrivalAt: 100.0,
            now: 100.1,
            idleThresholdSec: 1.2
        )
        precondition(brokenWake.needsFlush == true && brokenWake.requestKeyframe == true)

        // Deminiaturizing from Dock (`idleThresholdSec = 0`) always requests a fresh keyframe without destructive flush
        let deminiWake = VideoDecoderRecoveryState.shouldRequestKeyframeOnWake(
            rendererFailed: false,
            requiresFlushToResume: false,
            lastFrameArrivalAt: 100.0,
            now: 100.2,
            idleThresholdSec: 0
        )
        precondition(deminiWake.needsFlush == false && deminiWake.requestKeyframe == true)

        // Quick Cmd+Tab (< 1.2s since last frame) on a healthy stream avoids redundant keyframe requests
        let quickFocus = VideoDecoderRecoveryState.shouldRequestKeyframeOnWake(
            rendererFailed: false,
            requiresFlushToResume: false,
            lastFrameArrivalAt: 100.0,
            now: 100.4,
            idleThresholdSec: 1.2
        )
        precondition(quickFocus.needsFlush == false && quickFocus.requestKeyframe == false)

        // Backgrounded for 108s (exact Issue #53 scenario) -> requests fresh keyframe immediately on wake
        let longIdleWake = VideoDecoderRecoveryState.shouldRequestKeyframeOnWake(
            rendererFailed: false,
            requiresFlushToResume: false,
            lastFrameArrivalAt: 100.0,
            now: 208.0,
            idleThresholdSec: 1.2
        )
        precondition(longIdleWake.needsFlush == false && longIdleWake.requestKeyframe == true)
    }

    static func testLiveRendererWakeAndFlushCallbacks() {
        let renderer = VideoDisplayRenderer()
        let sema = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var keyframeRequests = 0
        renderer.onRequestKeyframe = {
            keyframeRequests += 1
            sema.signal()
        }

        // Deminiaturize wake (`idleThresholdSec = 0`) must fire `onRequestKeyframe` promptly
        renderer.refreshAfterWindowWake(idleThresholdSec: 0)
        precondition(
            sema.wait(timeout: .now() + .seconds(2)) == .success,
            "Expected refreshAfterWindowWake(idleThresholdSec: 0) to request an IDR keyframe"
        )
        precondition(keyframeRequests == 1)

        // Explicit flushAndRequestKeyframe forces an immediate keyframe request even within the 350ms debounce window
        renderer.flushAndRequestKeyframe()
        precondition(
            sema.wait(timeout: .now() + .seconds(2)) == .success,
            "Expected flushAndRequestKeyframe() to bypass debounce and request an IDR keyframe"
        )
        precondition(keyframeRequests == 2)
    }

    static func testFramePacerBurstAndCadence() {
        let eps = 1e-6
        let refresh60 = 1.0 / 60.0

        // 1. Steady 30fps stream arriving on time stays at minimal 2ms lead (zero queuing).
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            precondition(!pacer.isWanJitterMode)
            precondition(abs(pacer.maxJitterLeadSec - 0.050) < eps)
            var hostUS: UInt64 = 1_000_000
            for i in 0..<10 {
                let now = 100.0 + Double(i) * (1.0 / 30.0)
                let d = pacer.schedule(nowSec: now, hostTimestampUS: hostUS, isKeyframe: i == 0)
                precondition(abs((d.scheduledSec - now) - VideoFramePacer.initialLeadSec) < eps,
                             "Steady 30fps frame \(i) should schedule at +2ms, got \((d.scheduledSec - now) * 1000)ms")
                hostUS += 33_333
            }
        }

        // 2. 3-frame bursts arriving at once on 60Hz (17fps, 30fps, 45fps, 60fps):
        //    all 3 frames must stay within 50ms AND be >= 1 display refresh (16.67ms) apart!
        for (label, deltaUS) in [("17fps", UInt64(58_824)), ("30fps", 33_333), ("45fps", 22_222), ("60fps", 16_667)] {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            let now = 200.0
            let f1 = pacer.schedule(nowSec: now, hostTimestampUS: 10_000_000, isKeyframe: false)
            let f2 = pacer.schedule(nowSec: now, hostTimestampUS: 10_000_000 + deltaUS, isKeyframe: false)
            let f3 = pacer.schedule(nowSec: now, hostTimestampUS: 10_000_000 + deltaUS * 2, isKeyframe: false)

            let gap12 = f2.scheduledSec - f1.scheduledSec
            let gap23 = f3.scheduledSec - f2.scheduledSec
            precondition(gap12 >= refresh60 - eps, "\(label) burst gap12=\(gap12 * 1000)ms < 16.67ms")
            precondition(gap23 >= refresh60 - eps, "\(label) burst gap23=\(gap23 * 1000)ms < 16.67ms")
            precondition(f3.scheduledSec - now <= pacer.maxJitterLeadSec + eps,
                         "\(label) burst exceeded maxJitterLeadSec: \((f3.scheduledSec - now) * 1000)ms")
        }

        // 3. Two frames arriving 4ms apart (previously collided into same VSync because lastScheduledPTS <= nowSec):
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            let f1 = pacer.schedule(nowSec: 300.000, hostTimestampUS: 5_000_000, isKeyframe: false)
            let f2 = pacer.schedule(nowSec: 300.004, hostTimestampUS: 5_033_333, isKeyframe: false)
            let gap = f2.scheduledSec - f1.scheduledSec
            precondition(gap >= refresh60 - eps, "4ms-apart frames collided: gap=\(gap * 1000)ms")
            precondition(gap > 0.024, "Expected host 33ms cadence preservation, got gap=\(gap * 1000)ms")
        }

        // 4. Transient jitter spike must NOT permanently ratchet lead upward on steady 30fps stream:
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            var hostUS: UInt64 = 1_000_000
            _ = pacer.schedule(nowSec: 400.000, hostTimestampUS: hostUS, isKeyframe: true)
            hostUS += 33_333
            // Frame 1 arrives 15ms late; Frame 2 arrives back on original schedule -> acquires ~15ms lead.
            _ = pacer.schedule(nowSec: 400.048333, hostTimestampUS: hostUS, isKeyframe: false)
            hostUS += 33_333
            let afterSpike = pacer.schedule(nowSec: 400.066667, hostTimestampUS: hostUS, isKeyframe: false)
            let spikeLead = afterSpike.scheduledSec - 400.066667
            precondition(spikeLead > 0.010, "Expected pacing lead right after jitter spike, got \(spikeLead * 1000)ms")
            // Over the next 20 on-time frames, lead must smoothly bleed back down near 2ms.
            var lastLead = spikeLead
            for i in 3..<23 {
                hostUS += 33_333
                let now = 400.0 + Double(i) * (1.0 / 30.0)
                let d = pacer.schedule(nowSec: now, hostTimestampUS: hostUS, isKeyframe: false)
                lastLead = d.scheduledSec - now
            }
            precondition(lastLead < 0.003, "Expected jitter lead to drain back near 2ms, still \(lastLead * 1000)ms")
        }

        // 5. 120Hz ProMotion display uses 8.33ms minStep and preserves 60fps bursts cleanly:
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 120)
            let refresh120 = 1.0 / 120.0
            let now = 500.0
            let f1 = pacer.schedule(nowSec: now, hostTimestampUS: 1_000_000, isKeyframe: false)
            let f2 = pacer.schedule(nowSec: now, hostTimestampUS: 1_016_667, isKeyframe: false)
            let f3 = pacer.schedule(nowSec: now, hostTimestampUS: 1_033_334, isKeyframe: false)
            precondition(f2.scheduledSec - f1.scheduledSec >= refresh120 - eps)
            precondition(f3.scheduledSec - f2.scheduledSec >= refresh120 - eps)
            precondition(f3.scheduledSec - now < 0.035)
        }

        // 6. Live relay -> direct switch keeps PTS monotonically non-decreasing and updates isWanJitterMode:
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            pacer.setWanJitterMode(true)
            precondition(pacer.isWanJitterMode && abs(pacer.maxJitterLeadSec - 0.075) < eps)
            let now = 600.0
            _ = pacer.schedule(nowSec: now, hostTimestampUS: 1_000_000, isKeyframe: false)
            _ = pacer.schedule(nowSec: now, hostTimestampUS: 1_045_000, isKeyframe: false)
            let f3 = pacer.schedule(nowSec: now, hostTimestampUS: 1_090_000, isKeyframe: false)
            precondition(f3.scheduledSec - now > 0.055)
            // Switch to direct (50ms cap) while already scheduled past +55ms:
            pacer.setWanJitterMode(false)
            precondition(!pacer.isWanJitterMode)
            let f4 = pacer.schedule(nowSec: now + 0.001, hostTimestampUS: 1_135_000, isKeyframe: false)
            precondition(f4.scheduledSec >= f3.scheduledSec - eps, "PTS must stay monotonic on relay->direct switch")
        }

        // 7. NTP backward timestamp jump, zero timestamp, and long idle burst stay bounded and separated:
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            let f1 = pacer.schedule(nowSec: 700.0, hostTimestampUS: 50_000_000, isKeyframe: false)
            let f2 = pacer.schedule(nowSec: 700.0, hostTimestampUS: 40_000_000, isKeyframe: false) // backward jump
            precondition(f2.scheduledSec - f1.scheduledSec >= refresh60 - eps)
            let f3 = pacer.schedule(nowSec: 700.0, hostTimestampUS: 40_033_333, isKeyframe: false) // resumes delta
            precondition(f3.scheduledSec - f2.scheduledSec >= refresh60 - eps)
            // Long 2s host idle burst arriving together must NOT stall by 2s:
            pacer.reset()
            let i1 = pacer.schedule(nowSec: 800.0, hostTimestampUS: 1_000_000, isKeyframe: false)
            let i2 = pacer.schedule(nowSec: 800.0, hostTimestampUS: 3_000_000, isKeyframe: false)
            precondition(i2.scheduledSec - i1.scheduledSec >= refresh60 - eps)
            precondition(i2.scheduledSec - 800.0 <= pacer.maxJitterLeadSec + eps)
        }

        // 8. Fresh IDR during deep backlog flushes and jumps back to +2ms:
        do {
            var pacer = VideoFramePacer()
            pacer.setDisplayRefreshRate(hz: 60)
            let now = 900.0
            _ = pacer.schedule(nowSec: now, hostTimestampUS: 1_000_000, isKeyframe: false)
            _ = pacer.schedule(nowSec: now, hostTimestampUS: 1_033_333, isKeyframe: false)
            _ = pacer.schedule(nowSec: now, hostTimestampUS: 1_066_666, isKeyframe: false) // backlog ~50ms > 36ms
            let idr = pacer.schedule(nowSec: now + 0.001, hostTimestampUS: 1_100_000, isKeyframe: true)
            precondition(idr.shouldFlushForBacklog)
            precondition(abs((idr.scheduledSec - (now + 0.001)) - VideoFramePacer.initialLeadSec) < eps)
        }
    }

    static func main() {
        testStateMachineTransitions()
        testWakeRefreshPolicy()
        testLiveRendererWakeAndFlushCallbacks()
        testFramePacerBurstAndCadence()
        print("VideoDecoderRecoveryTests (#53 + FramePacer): all assertions passed!")
    }
}
