import SwiftUI
import XCTest
@testable import OpenUUApp

final class DisplayPreviewTests: XCTestCase {
    private func message(_ fields: [String: Any]) throws -> ControlEventMessage {
        try JSONDecoder().decode(ControlEventMessage.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testHostRefreshesAfterUnlockAndDisplayChanges() {
        var refresh = DisplayPreviewRefresh()
        XCTAssertFalse(refresh.didSendLockState(unlocked: true))
        XCTAssertTrue(refresh.didSendLockState(unlocked: false))
        XCTAssertFalse(refresh.didSendLockState(unlocked: false))
        XCTAssertTrue(refresh.didSendLockState(unlocked: true))
        XCTAssertFalse(refresh.didSendLockState(unlocked: true))

        let primary = MultiWindowCaptureManager.fullDesktopWindowID
        func list(_ titles: [String], app: String = "Notes") -> [RemoteAppSummary] {
            let windows = titles.enumerated().map { index, title in
                RemoteAppWindowBrief(window_id: primary + UInt32(index), title: title, is_minimized: false,
                                     is_fullscreen: false, location_hint: index == 0 ? "主屏" : "副屏")
            }
            return [
                RemoteAppSummary(bundle_id: MultiWindowCaptureManager.fullDesktopBundleID, name: "Desktop",
                                 pid: 0, window_count: 1, icon_png_b64: nil, windows: windows),
                RemoteAppSummary(bundle_id: app, name: app, pid: 1, window_count: 1, icon_png_b64: nil),
            ]
        }
        XCTAssertFalse(refresh.didSendAppList(list(["A · 1920×1080"])))
        XCTAssertFalse(refresh.didSendAppList(list(["A · 1920×1080"], app: "Safari")))
        XCTAssertTrue(refresh.didSendAppList(list(["A · 1920×1080", "B · 1920×1080"])))
        XCTAssertTrue(refresh.didSendAppList(list(["A · 2560×1440", "B · 1920×1080"])))
        XCTAssertTrue(refresh.didSendAppList(list(["A · 2560×1440"])))
        XCTAssertFalse(refresh.didSendAppList(list(["A · 2560×1440"])))
    }

    @MainActor
    func testDisplayPreviewLifecycle() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RemotePeerSession(id: "preview", sessionIndex: 0, alias: "Preview", target: "",
                                        dockProxyManager: DockProxyManager(cacheRoot: root))
        session.phase = .connected
        let primary = MultiWindowCaptureManager.fullDesktopWindowID
        let displays: [[String: Any]] = [
            ["window_id": primary, "title": "Primary · 2048×1152", "location_hint": "主屏"],
            ["window_id": primary + 1, "title": "Secondary · 1920×1080", "location_hint": "副屏"]
        ]
        let list = try message(["type": "list_apps_resp", "apps": [
            ["bundle_id": MultiWindowCaptureManager.fullDesktopBundleID, "windows": displays]
        ]])
        func deliver(_ event: ControlEventMessage) async {
            session.bridge.onControlEvent?(event)
            await Task.yield()
        }
        await deliver(list)
        let token = try XCTUnwrap(session.displayPreviews.id)
        XCTAssertTrue(session.displayPreviews.images.isEmpty)
        let sample = ImageRenderer(content: LinearGradient(colors: [.teal, .blue, .purple],
            startPoint: .topLeading, endPoint: .bottomTrailing).frame(width: 320, height: 180))
        let data = try XCTUnwrap(ScreenCaptureEngine.previewJPEG(XCTUnwrap(sample.cgImage)))
        func frame(_ selector: UInt32, _ id: UInt64) throws -> ControlEventMessage {
            try message(["type": "display_preview", "preview_id": id, "window_id": selector,
                         "image_b64": data.base64EncodedString()])
        }
        await deliver(try frame(primary, token &+ 1))
        await deliver(try frame(primary + 2, token))
        XCTAssertTrue(session.displayPreviews.images.isEmpty)
        await deliver(try frame(primary, token))
        let first = try XCTUnwrap(session.displayPreviews.images[primary])
        await deliver(list)
        XCTAssertEqual(session.displayPreviews.id, token)
        XCTAssertTrue(session.displayPreviews.images[primary] === first)
        await deliver(try frame(primary + 1, token))
        let second = try XCTUnwrap(session.displayPreviews.images[primary + 1])
        await deliver(try frame(primary, token))
        XCTAssertFalse(session.displayPreviews.images[primary] === first)
        XCTAssertTrue(session.displayPreviews.images[primary + 1] === second)
        let picker = ImageRenderer(content: RemoteDesktopPicker(session: session).frame(width: 720))
        picker.scale = 2
        XCTAssertNotNil(picker.cgImage)
        await deliver(try message(["type": "host_lock_state", "phase": 2]))
        XCTAssertTrue(session.displayPreviews.images.isEmpty)
        XCTAssertNotNil(picker.cgImage)
        await deliver(try frame(primary, token))
        XCTAssertTrue(session.displayPreviews.images.isEmpty)
        let wallpaper = try frame(primary | DisplayPreviews.wallpaperFlag, token)
        await deliver(wallpaper)
        let locked = try XCTUnwrap(session.displayPreviews.images[primary])
        XCTAssertNotNil(picker.cgImage)
        await deliver(try message(["type": "host_lock_state", "phase": 3]))
        await deliver(try message(["type": "host_lock_state", "phase": 4]))
        await deliver(try frame(primary, token))
        XCTAssertTrue(session.displayPreviews.images[primary] === locked)
        // 解锁和显示器变化后，沿用原来的订阅编号就能收到补发的预览
        await deliver(try message(["type": "host_lock_state", "phase": 1]))
        await deliver(wallpaper)
        XCTAssertTrue(session.displayPreviews.images.isEmpty)
        await deliver(try frame(primary, token))
        XCTAssertNotNil(session.displayPreviews.images[primary])
        await deliver(try message(["type": "list_apps_resp", "apps": [
            ["bundle_id": MultiWindowCaptureManager.fullDesktopBundleID, "windows": [displays[0]]]
        ]]))
        XCTAssertTrue(session.displayPreviews.images.isEmpty)
        XCTAssertEqual(session.displayPreviews.id, token)
        await deliver(try frame(primary, token))
        XCTAssertNotNil(session.displayPreviews.images[primary])
        session.cleanupSessionWindows()
        XCTAssertNil(session.displayPreviews.id)
    }
}
