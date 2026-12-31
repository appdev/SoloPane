import AppKit
import XCTest
@testable import OpenUUApp

@MainActor
final class HoverTitlebarTests: XCTestCase {
    private struct Fixture {
        let window: NSWindow
        let view: ProxyInteractiveView
        let bar: HoverTitlebarView
        let handle: HoverHandleView

        @MainActor
        init(size: NSSize = NSSize(width: 960, height: 640)) throws {
            _ = NSApplication.shared
            let client = DockProxyIPCClient(socketPath: "", appKey: "test", generation: 1)
            view = ProxyInteractiveView(bridge: IPCProxyInputSink(client: client), renderer: VideoDisplayRenderer())
            // Off screen, so the real pointer never ends up inside.
            window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            view.updateTitle("Using AI With Mobile Notes")
            view.layoutSubtreeIfNeeded()
            bar = try XCTUnwrap(view.subviews.compactMap { $0 as? HoverTitlebarView }.first)
            handle = try XCTUnwrap(view.subviews.compactMap { $0 as? HoverHandleView }.first)
        }

        @MainActor
        func hit(_ x: CGFloat, _ depth: CGFloat) -> NSView? {
            view.hitTest(NSPoint(x: x, y: view.bounds.height - depth))
        }

        @MainActor
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ depth: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: view.bounds.height - depth), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }

        @MainActor
        func move(_ x: CGFloat, _ depth: CGFloat) throws {
            view.mouseMoved(with: try event(.mouseMoved, x, depth))
            view.layoutSubtreeIfNeeded()
        }

        /// Delivers the click to whatever is under the pointer, like AppKit does.
        @MainActor
        func click(_ x: CGFloat, _ depth: CGFloat) throws {
            let target = try XCTUnwrap(hit(x, depth))
            target.mouseDown(with: try event(.leftMouseDown, x, depth))
            if target === view { view.mouseUp(with: try event(.leftMouseUp, x, depth)) }
            view.layoutSubtreeIfNeeded()
        }
    }

    private func wait(_ seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    private let openWait = ProxyInteractiveView.hoverOpenDelay + 0.15
    private let closeWait = ProxyInteractiveView.hoverCloseDelay + 0.2

    func testClickingHandleOpensToolbarImmediately() throws {
        let f = try Fixture()
        XCTAssertFalse(f.handle.isHidden)
        XCTAssertGreaterThanOrEqual(f.handle.frame.width, 100)
        XCTAssertGreaterThanOrEqual(f.handle.frame.height, 14)
        try f.move(200, 60)
        XCTAssertTrue(f.handle.isExpanded)
        for x in [f.handle.frame.minX + 2, f.handle.frame.midX, f.handle.frame.maxX - 2] {
            for depth: CGFloat in [1, 13] {
                try f.click(x, depth)
                XCTAssertFalse(f.bar.isHidden)
                XCTAssertEqual(f.bar.frame.maxY, f.view.bounds.maxY)
                // Clicking the remote gets the toolbar out of the way at once.
                try f.click(480, 200)
                XCTAssertTrue(f.bar.isHidden)
            }
        }
    }

    func testRestingOnHandleOpensToolbar() async throws {
        let f = try Fixture()
        try f.move(440, 12)
        try f.move(450, 10)
        XCTAssertTrue(f.bar.isHidden)
        try await wait(openWait)
        XCTAssertFalse(f.bar.isHidden)
        XCTAssertTrue(f.handle.isHidden)
        // A click meant for the handle must not press the button that just appeared there.
        for x in stride(from: f.handle.frame.minX + 1, to: f.handle.frame.maxX, by: 10) {
            XCTAssertTrue(f.hit(x, 10) === f.bar)
        }
        try await wait(0.3)
        XCTAssertTrue(stride(from: f.handle.frame.minX + 1, to: f.handle.frame.maxX, by: 10)
            .contains { f.hit($0, 10) is NSButton })
    }

    func testRemoteTopEdgeStaysClickable() async throws {
        let f = try Fixture()
        // Tabs and menus beside and below the handle belong to the remote.
        for (x, depth) in [(240, 3), (400, 3), (560, 3), (480, 16), (480, 30)] as [(CGFloat, CGFloat)] {
            try f.move(x, depth)
            XCTAssertTrue(f.hit(x, depth) === f.view)
            try await wait(openWait)
            XCTAssertTrue(f.bar.isHidden)
        }
        // Passing across the handle, or over it down to a tab.
        for x in stride(from: CGFloat(400), through: 560, by: 10) {
            try f.move(x, 5)
            try await wait(0.02)
        }
        try f.move(480, 5)
        try f.move(480, 25)
        try await wait(openWait)
        XCTAssertTrue(f.bar.isHidden)
        // A right click on the handle goes to the remote and does not open the toolbar.
        try f.move(480, 5)
        try XCTUnwrap(f.hit(480, 5)).rightMouseDown(with: try f.event(.rightMouseDown, 480, 5))
        try f.move(482, 5)
        try await wait(openWait)
        XCTAssertTrue(f.bar.isHidden)
    }

    func testRemoteDragDoesNotOpenToolbar() async throws {
        let f = try Fixture()
        f.view.mouseDown(with: try f.event(.leftMouseDown, 300, 20))
        try f.move(300, 20)
        try f.move(480, 5)
        try await wait(openWait)
        XCTAssertTrue(f.bar.isHidden)
    }

    func testToolbarStaysOpenWhileReachingButtons() async throws {
        let f = try Fixture()
        try f.click(480, 5)
        let bar = f.bar.frame
        // Both ends, and slightly outside the bar as well.
        for (x, depth) in [(bar.minX + 10, 30), (bar.maxX - 10, 30), (bar.maxX + 20, 10),
                           (480, bar.height + 20)] as [(CGFloat, CGFloat)] {
            try f.move(x, depth)
            try await wait(closeWait)
            XCTAssertFalse(f.bar.isHidden)
        }
        // Slipping off for a moment is fine, leaving is not.
        try f.move(480, 200)
        try await wait(0.3)
        XCTAssertFalse(f.bar.isHidden)
        try f.move(480, 20)
        try await wait(closeWait)
        XCTAssertFalse(f.bar.isHidden)
        try f.move(480, 200)
        try await wait(closeWait)
        XCTAssertTrue(f.bar.isHidden)
        XCTAssertFalse(f.handle.isHidden)
    }

    func testToolbarStaysOpenBetweenAdjustments() async throws {
        let f = try Fixture()
        var muteClicks = 0
        f.view.onToggleAudioMute = { muteClicks += 1 }
        f.view.setAudioMuted(false)
        try f.click(480, 5)
        let mute = try XCTUnwrap(f.bar.subviews.compactMap { $0 as? NSButton }
            .first { $0.toolTip == L10n.t("proxy.audio_on_tip") })
        for _ in 0..<2 {
            mute.performClick(nil)
            // The pointer ends up outside, as after picking an item from a menu.
            try f.move(480, 200)
            try await wait(closeWait)
            XCTAssertFalse(f.bar.isHidden)
        }
        XCTAssertEqual(muteClicks, 2)
        try await wait(ProxyInteractiveView.hoverAdjustDelay)
        XCTAssertTrue(f.bar.isHidden)
    }

    func testNarrowWindowKeepsEveryAction() throws {
        let f = try Fixture(size: NSSize(width: 280, height: 320))
        let desktop = MultiWindowCaptureManager.fullDesktopWindowID
        f.view.remoteWindowID = desktop
        f.view.setRemoteHostOS("windows")
        f.view.setHostDisplays([.init(windowID: desktop, title: "A", locationHint: ""),
                                .init(windowID: desktop + 1, title: "B", locationHint: "")], selectedWindowID: desktop)
        try f.click(140, 5)
        XCTAssertFalse(f.bar.isHidden)
        XCTAssertTrue(f.view.bounds.contains(f.bar.frame))
        let actions = f.bar.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        XCTAssertGreaterThanOrEqual(actions.count, 7)
        for action in actions {
            XCTAssertTrue(f.bar.bounds.contains(action.frame))
            XCTAssertGreaterThanOrEqual(min(action.frame.width, action.frame.height), 26)
            XCTAssertFalse(actions.contains { $0 !== action && $0.frame.intersects(action.frame) })
        }
    }

    func testDetachedToolbarReplacesHandle() async throws {
        let f = try Fixture()
        try f.click(480, 5)
        f.view.isHoverBarSuppressed = true
        XCTAssertTrue(f.bar.isHidden)
        XCTAssertTrue(f.handle.isHidden)
        try f.move(480, 3)
        try await wait(openWait)
        XCTAssertTrue(f.bar.isHidden)
        XCTAssertTrue(f.hit(480, 3) === f.view)
        f.view.isHoverBarSuppressed = false
        XCTAssertTrue(f.bar.isHidden)
        XCTAssertFalse(f.handle.isHidden)
    }

    func testBackgroundStaysDarkOverWhiteContent() throws {
        let f = try Fixture()
        let color = try XCTUnwrap(f.bar.layer?.backgroundColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB))
        let brightest = [color.redComponent, color.greenComponent, color.blueComponent]
            .map { $0 * color.alphaComponent + (1 - color.alphaComponent) }.max() ?? 1
        XCTAssertLessThan(brightest, 0.2)
    }
}
