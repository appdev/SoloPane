import AppKit
import XCTest
@testable import OpenUUApp

final class HostLockTests: XCTestCase {
    func testHostSessionEndPolicy() {
        let cases: [(active: Bool, alwaysLock: Bool, autoUnlocked: Bool, relock: Bool, expected: Bool)] = [
            (false, true, true, true, false),   // Idle exit or duplicate cleanup.
            (false, false, true, true, false),
            (true, true, false, false, true),
            (true, true, true, true, true),
            (true, false, true, true, true),
            (true, false, false, true, false),
            (true, false, true, false, false),
            (true, false, false, false, false),
        ]
        for c in cases {
            XCTAssertEqual(AppState.shouldRelockOnHostEnd(
                active: c.active, lockOnDisconnect: c.alwaysLock,
                unlockedByOpenUU: c.autoUnlocked, relockAfterAutoUnlock: c.relock
            ), c.expected, "\(c)")
        }
    }

    /// 关掉最后一个窗口就算退出投屏，连接还在也要锁回去；马上换个应用打开则不锁。
    @MainActor
    func testIdleRelockTimer() async throws {
        var fired = 0
        let timer = IdleRelockTimer(closeDelay: .milliseconds(100), openDelay: .milliseconds(400)) { fired += 1 }
        func wait(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

        timer.windowCountChanged(1)
        try await wait(200)
        XCTAssertEqual(fired, 0)

        timer.windowCountChanged(0)
        timer.windowCountChanged(0)
        try await wait(250)
        XCTAssertEqual(fired, 1)

        timer.windowCountChanged(0)
        timer.waitForWindow()
        try await wait(200)
        XCTAssertEqual(fired, 1)
        timer.windowCountChanged(1)
        try await wait(400)
        XCTAssertEqual(fired, 1)

        timer.waitForWindow()
        try await wait(600)
        XCTAssertEqual(fired, 2)

        timer.windowCountChanged(0)
        timer.cancel()
        try await wait(250)
        XCTAssertEqual(fired, 2)
    }

    func testPresentationMatrix() {
        for available in [false, true] {
            for phase in 0...4 {
                let state = HostLockStateSnapshot(phase: phase, autoUnlockAvailable: available)
                XCTAssertEqual(state.presentation(isFullDesktop: false, dismissed: false),
                               phase < 2 ? .hidden : .overlay(retry: available && phase != 3))
                XCTAssertEqual(state.presentation(isFullDesktop: true, dismissed: false),
                               phase < 3 ? .hidden : .notice(dismissible: phase == 4))
                XCTAssertEqual(state.presentation(isFullDesktop: true, dismissed: true),
                               phase == 3 ? .notice(dismissible: false) : .hidden)
            }
        }
    }

    @MainActor
    func testDesktopBeforeFirstFrameAndWindowIDChanges() async throws {
        _ = NSApplication.shared
        let client = DockProxyIPCClient(socketPath: "", appKey: "test", generation: 1)
        let sink = IPCProxyInputSink(client: client)
        let desktop = ProxyInteractiveView(bridge: sink, renderer: VideoDisplayRenderer(), isFullDesktopProxy: true)
        let view = ProxyInteractiveView(bridge: sink, renderer: VideoDisplayRenderer())
        let center = NSPoint(x: 480, y: 320)
        for surface in [desktop, view] {
            surface.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
            surface.setHostLockState(.init(phase: 2))
            surface.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(desktop.hitTest(center) === desktop)
        XCTAssertFalse(view.hitTest(center) === view)
        var manualRequests = 0
        view.onRequestOpenFullDesktop = { manualRequests += 1 }
        for phase in 2...4 {
            view.setHostLockState(.init(phase: phase))
            view.layoutSubtreeIfNeeded()
            let manual = try XCTUnwrap(button(in: view, title: L10n.t("lock.btn_manual_unlock")))
            manual.performClick(nil)
            XCTAssertNil(button(in: view, title: L10n.t("lock.btn_retry")))
        }
        XCTAssertEqual(manualRequests, 3)
        let first = MultiWindowCaptureManager.fullDesktopWindowID
        for id in [first, first + 15] {
            view.remoteWindowID = id
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.hitTest(center) === view)
            let close = try XCTUnwrap(button(in: view, title: "✕"))
            let rect = close.convert(close.bounds, to: view)
            XCTAssertTrue(view.hitTest(NSPoint(x: rect.midX, y: rect.midY)) === close)
            XCTAssertTrue(view.hitTest(NSPoint(x: center.x, y: rect.midY)) === view)
            XCTAssertLessThan(rect.maxY, view.bounds.height - 34)
            close.performClick(nil)
            view.setHostLockState(.init(phase: 4))
            XCTAssertNil(button(in: view, title: "✕"))
            view.setHostLockState(.init(phase: 1))
            view.setHostLockState(.init(phase: 4))
        }
        view.remoteWindowID = first + 16
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.hitTest(center) === view)
    }

    @MainActor
    private func button(in view: NSView, title: String) -> NSButton? {
        guard !view.isHidden else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews {
            if let found = button(in: child, title: title) { return found }
        }
        return nil
    }
}
