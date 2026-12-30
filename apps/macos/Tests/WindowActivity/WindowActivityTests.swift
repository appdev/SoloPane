import XCTest
@testable import OpenUUApp

final class WindowActivityTests: XCTestCase {
    func testFocusMovesBandwidthBeforeFPSGraceExpires() {
        var policy = DesktopWindowActivity()
        let engine = ScreenCaptureEngine()
        engine.networkTier = .wanDirect
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 2000,
                                               totalBitrateKbps: 2600, cc: true)
        func rates(_ time: Double, thirdWindow: Bool = false) -> [Int] {
            _ = policy.evaluate(popovers: [1: false, 2: false, 3: !thirdWindow], mobile: false, now: time)
            let ids: [UInt32] = thirdWindow ? [1, 2, 3] : [1, 2]
            return ids.map { id in
                engine.applyDesktopActivity(policy.states[id] ?? .active, share: policy.shares[id])
                return engine.computeTargetBitrate(width: 1920, height: 1080, fps: 30)
            }
        }
        policy.focused = 1
        XCTAssertEqual(rates(0), [2_000_000, 600_000])
        policy.focused = 2
        XCTAssertEqual(rates(0.1), [600_000, 2_000_000])
        XCTAssertEqual(policy.states[1], .active)
        XCTAssertEqual(rates(1.7), [600_000, 2_000_000])
        XCTAssertEqual(policy.states[1], .background)
        policy.input(1, scroll: true, now: 2)
        XCTAssertEqual(rates(2), [1_300_000, 1_300_000])
        policy.occluded = [1]
        _ = rates(3)
        _ = rates(4)
        XCTAssertNil(policy.shares[1])
        XCTAssertEqual(policy.shares[2]?.totalWeight, 10)
        policy.occluded = []
        // The third window opens before the transport updates its two-window limit.
        XCTAssertEqual(rates(4.4, thirdWindow: true), [487_500, 1_625_000, 487_500])
        engine.networkTier = .wanRelay
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 2000)
        XCTAssertEqual(rates(4.5), [600_000, 2_000_000])
        policy.focused = 0
        _ = rates(5)
        XCTAssertTrue(policy.shares.isEmpty)
    }

    func testVisibleFocusSurvivesLocalBlurUntilHiddenClosedOrReplaced() {
        var state = RemoteWindowVisibility()
        state.update(id: 1, focused: true, hidden: false)
        let visible = state
        state.update(id: 1, focused: false, hidden: false)
        XCTAssertEqual(state, visible)
        state.update(id: 2, focused: true, hidden: false)
        state.update(id: 1, focused: false, hidden: false, closed: true)
        XCTAssertEqual(state.focusedID, 2)

        state.update(id: 2, focused: false, hidden: true)
        XCTAssertEqual(state.focusedID, 0)
        XCTAssertEqual(state.occluded, [2])
        state.update(id: 2, focused: false, hidden: false, closed: true)
        XCTAssertEqual(state, RemoteWindowVisibility())

        state.update(id: 3, focused: true, hidden: false)
        state.update(id: 3, focused: false, hidden: false, closed: true)
        XCTAssertEqual(state.focusedID, 0)
        state.update(id: 4, focused: true, hidden: false)
        XCTAssertEqual(state.focusedID, 4)
    }

    func testGraceAndGate() {
        var policy = DesktopWindowActivity()
        func check(_ t: Double, ids: Set<UInt32> = [1, 2], mobile: Bool = false) -> WindowStreamActivityState {
            var popovers = Dictionary(uniqueKeysWithValues: ids.map { ($0, false) })
            popovers[3] = true
            _ = policy.evaluate(popovers: popovers, mobile: mobile, now: t)
            return policy.states[2] ?? .active
        }
        XCTAssertEqual(check(0), .active)
        policy.focused = 1
        XCTAssertEqual(check(1, ids: [2]), .active)
        XCTAssertEqual(check(2), .active)
        XCTAssertEqual(check(3.49), .active)
        XCTAssertEqual(check(3.5), .background)
        XCTAssertNil(policy.states[3])
        policy.occluded = [2]
        XCTAssertEqual(check(4), .background)
        XCTAssertEqual(check(4.5), .paused)
        policy.occluded = []
        XCTAssertEqual(check(5), .active)
        XCTAssertEqual(check(7), .background)
        policy.focused = 2
        XCTAssertEqual(check(7), .active)
        policy.focused = 0
        policy.occluded = [2]
        XCTAssertEqual(check(8), .active)
        XCTAssertEqual(check(9), .paused)
        XCTAssertEqual(check(9, ids: [2]), .active)
        XCTAssertEqual(check(10), .active)
        XCTAssertEqual(check(11), .paused)
        XCTAssertEqual(check(11, mobile: true), .active)
    }

    func testInputAndScroll() {
        var policy = DesktopWindowActivity()
        policy.focused = 1
        policy.occluded = [2]
        func check(_ t: Double) -> WindowStreamActivityState {
            _ = policy.evaluate(popovers: [1: false, 2: false], mobile: false, now: t)
            return policy.states[2] ?? .active
        }
        XCTAssertEqual(check(0), .active)
        XCTAssertEqual(check(1), .paused)
        policy.input(2, scroll: true, now: 1)
        XCTAssertEqual(check(1), .active)
        XCTAssertEqual(check(2.99), .active)
        XCTAssertEqual(check(3), .paused)
        policy.input(2, scroll: false, now: 3)
        XCTAssertEqual(check(3), .active)
        XCTAssertEqual(check(8), .active)
    }

    func testBackgroundKeepsDimensions() {
        let engine = ScreenCaptureEngine()
        let size = CGSize(width: 1280, height: 720)
        let dims = engine.effectiveEncodeDimensions(for: size)
        let normal = engine.computeTargetBitrate(width: 1280, height: 720, fps: 60)
        engine.applyDesktopActivity(.background)
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 1280 * 720), 5)
        XCTAssertEqual(engine.computeTargetBitrate(width: 1280, height: 720, fps: 5), normal * 3 / 10)
        XCTAssertTrue(dims == engine.effectiveEncodeDimensions(for: size))
        XCTAssertNil(engine.idleRefinementDelay(frameInterval: 0.2))
        engine.applyDesktopActivity(.active)
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 1280 * 720), 60)
    }

    func testIdleCadenceOnlyOnActiveDirectStreams() {
        let engine = ScreenCaptureEngine()
        engine.networkTier = .lan
        XCTAssertNil(engine.idleCadenceInterval(frameInterval: 1.0 / 60.0))
        engine.networkTier = .wanRelay
        XCTAssertNil(engine.idleCadenceInterval(frameInterval: 1.0 / 30.0))

        engine.networkTier = .wanDirect
        // 静止时最高 30fps，采集本身更慢时跟随采集间隔。
        XCTAssertEqual(engine.idleCadenceInterval(frameInterval: 1.0 / 45.0)!, 1.0 / 30.0, accuracy: 1e-9)
        XCTAssertEqual(engine.idleCadenceInterval(frameInterval: 1.0 / 20.0)!, 1.0 / 20.0, accuracy: 1e-9)

        engine.applyDesktopActivity(.background)
        XCTAssertNil(engine.idleCadenceInterval(frameInterval: 1.0 / 30.0))
        engine.applyDesktopActivity(.active)
        XCTAssertNotNil(engine.idleCadenceInterval(frameInterval: 1.0 / 30.0))
    }

    func testAutoCaptureHonorsStableDirectLimitsAndHardwareFallback() {
        let engine = ScreenCaptureEngine()
        engine.networkTier = .wanDirect
        let desktop = CGSize(width: 1920, height: 1080)
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 1920, maxFPS: 30, maxBitrateKbps: 3000, cc: true)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: desktop).w, 1920)
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 1920 * 1080), 30)
        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: desktop).w, 2560)
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 60, encodedPixels: 2560 * 1440), 60)
        engine.clientQuality = .default
        engine.relayBudget = RelayStreamBudget(maxLongEdge: 3840, maxFPS: 45, maxBitrateKbps: 20_000, cc: true)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: desktop).w, 3840)
        XCTAssertTrue(engine.leaveNativeSize(longEdge: 3840))
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: desktop).w, 2560)
    }

    func testNativeSizeOpensWithoutAnotherBudgetUpdate() async throws {
        let engine = ScreenCaptureEngine()
        engine.networkTier = .wanDirect
        engine.clientQuality = ClientStreamQualityConfig(mode: .high)
        let size = CGSize(width: 1920, height: 1080)
        engine.setRelayBudget(RelayStreamBudget(maxLongEdge: 2560, maxFPS: 60, maxBitrateKbps: 20_000, cc: true))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNotNil(engine.pendingNativeDetail)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 2560)
        // The budget never changes again, so only the timer can trigger the switch.
        try await Task.sleep(for: .seconds(5.5))
        XCTAssertNil(engine.pendingNativeDetail)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 3840)
    }
}
