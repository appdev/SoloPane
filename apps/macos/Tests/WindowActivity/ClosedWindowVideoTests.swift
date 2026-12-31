import AppKit
import XCTest
@testable import OpenUUApp

/// 关窗后路上还有没到的视频包，窗口不能因此自己又打开并停在旧画面上。
final class ClosedWindowVideoTests: XCTestCase {
    @MainActor
    func testLateDesktopVideoDoesNotReopenWindow() async throws {
        try await assertLateVideoOpensNothing(windowID: MultiWindowCaptureManager.fullDesktopWindowID)
    }

    @MainActor
    func testLateAppVideoDoesNotOpenFallbackWindow() async throws {
        try await assertLateVideoOpensNothing(windowID: 42)
    }

    @MainActor
    private func assertLateVideoOpensNothing(windowID: UInt32) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let proxies = DockProxyManager(cacheRoot: root)
        defer { proxies.terminateAll() }
        let session = RemotePeerSession(id: "closed", sessionIndex: 0, alias: "Closed", target: "",
                                        dockProxyManager: proxies)
        session.phase = .connected

        let gone = try JSONDecoder().decode(
            ControlEventMessage.self, from: Data(#"{"type":"window_topology","windows":[]}"#.utf8))
        session.bridge.onControlEvent?(gone)
        await Task.yield()
        session.bridge.onVideoFrame?(EncodedVideoPacket(
            codec: 2, flags: 1, windowID: windowID, timestampUS: 1, width: 1920, height: 1080, data: Data([0, 0, 0, 1])))
        // 应用窗口有 160ms 的兜底等待，要等它过去再看结果
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertTrue(session.openedBundleIDs.isEmpty)
        XCTAssertEqual(session.openWindowCount, 0)
    }
}
