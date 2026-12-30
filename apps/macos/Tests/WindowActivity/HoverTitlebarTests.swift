import AppKit
import XCTest
@testable import OpenUUApp

final class HoverTitlebarTests: XCTestCase {
    @MainActor
    func testRemoteTopEdgeStaysClickable() async throws {
        _ = NSApplication.shared
        let client = DockProxyIPCClient(socketPath: "", appKey: "test", generation: 1)
        let view = ProxyInteractiveView(bridge: IPCProxyInputSink(client: client), renderer: VideoDisplayRenderer())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        view.updateTitle("Using AI With Mobile Notes")
        view.layoutSubtreeIfNeeded()
        func move(_ x: CGFloat, _ depth: CGFloat) throws {
            let point = NSPoint(x: x, y: view.bounds.height - depth)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            view.mouseMoved(with: event)
            view.layoutSubtreeIfNeeded()
        }
        let bar = try XCTUnwrap(view.subviews.first { $0 is NSVisualEffectView })
        try move(480, 20)
        XCTAssertTrue(bar.isHidden)
        try move(240, 3)
        XCTAssertTrue(bar.isHidden)
        try move(480, 3)
        XCTAssertFalse(bar.isHidden)
        try move(460, 22)
        XCTAssertTrue(view.hitTest(NSPoint(x: 460, y: 618)) === view)
        try move(480, 58)
        XCTAssertFalse(bar.isHidden)
        try move(480, 100)
        XCTAssertTrue(bar.isHidden)
        window.setContentSize(NSSize(width: 280, height: 320))
        let desktop = MultiWindowCaptureManager.fullDesktopWindowID
        view.remoteWindowID = desktop
        view.setRemoteHostOS("windows")
        view.setHostDisplays([.init(windowID: desktop, title: "A", locationHint: ""),
                              .init(windowID: desktop + 1, title: "B", locationHint: "")], selectedWindowID: desktop)
        try move(140, 4)
        XCTAssertFalse(bar.isHidden)
        XCTAssertTrue(view.bounds.contains(bar.frame))
        let actions = bar.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        XCTAssertGreaterThanOrEqual(actions.count, 7)
        for action in actions {
            XCTAssertTrue(bar.bounds.contains(action.frame))
            XCTAssertFalse(actions.contains { $0 !== action && $0.frame.intersects(action.frame) })
        }
        view.isHoverBarSuppressed = true
        try move(140, 3)
        XCTAssertTrue(bar.isHidden)
    }
}
