import AppKit
import XCTest
@testable import OpenUUApp

final class AdaptiveDetailTests: XCTestCase {
    func testResidualFramesDoNotDelayReadingButPressureAndResizesDo() {
        var state = VideoStillness()
        let size = CGSize(width: 1920, height: 1080)
        state.noteFrame(size: size, bytes: 100, busy: false, now: 0)
        XCTAssertEqual(state.quietAfter, 0.55)
        state.noteFrame(size: size, bytes: 1024, busy: false, now: 0.5)
        state.noteFrame(size: size, bytes: 120, busy: false, now: 1)
        XCTAssertEqual(state.quietAfter, 1.05, accuracy: 0.001)
        state.noteFrame(size: size, bytes: 50, busy: true, now: 2)
        state.noteFrame(size: size, bytes: 8000, busy: false, now: 2.5)
        XCTAssertEqual(state.quietAfter, 4)
        state.noteFrame(size: CGSize(width: 1280, height: 720), bytes: 100, busy: false, now: 5)
        XCTAssertEqual(state.quietAfter, 5.55, accuracy: 0.001)
    }

    func testAutoOnlySharpensEnlargedStillFrames() {
        let size = CGSize(width: 1920, height: 1080)
        let large = CGSize(width: 2560, height: 1440)
        XCTAssertEqual(VideoEnhanceLevel.resolved(stillSize: size, displaySize: large, interacting: false), .low)
        XCTAssertEqual(VideoEnhanceLevel.resolved(stillSize: size, displaySize: large, interacting: true), .off)
        XCTAssertEqual(VideoEnhanceLevel.resolved(stillSize: nil, displaySize: large, interacting: false), .off)
        XCTAssertEqual(VideoEnhanceLevel.resolved(stillSize: size, displaySize: size, interacting: false), .off)
        XCTAssertEqual(VideoEnhanceLevel.resolved(stillSize: large, displaySize: size, interacting: false), .off)
    }

    @MainActor
    func testInteractionSuspendsAuto() async throws {
        _ = NSApplication.shared
        let client = DockProxyIPCClient(socketPath: "", appKey: "test", generation: 1)
        let renderer = VideoDisplayRenderer()
        let view = ProxyInteractiveView(bridge: IPCProxyInputSink(client: client), renderer: renderer)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.layoutIfNeeded()
        renderer.onStillImageChanged?(CGSize(width: 640, height: 360))
        XCTAssertEqual(renderer.enhanceLevel, .low)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        view.mouseDown(with: event)
        XCTAssertEqual(renderer.enhanceLevel, .off)
        view.mouseUp(with: event)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(renderer.enhanceLevel, .low)
        renderer.onStillImageChanged?(nil)
        XCTAssertEqual(renderer.enhanceLevel, .off)
    }
}
