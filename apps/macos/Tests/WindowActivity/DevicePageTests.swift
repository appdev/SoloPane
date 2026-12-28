import SwiftUI
import XCTest
@testable import OpenUUApp

@MainActor
final class DevicePageTests: XCTestCase {
    private typealias Capture = MultiWindowCaptureManager

    func testExtraDisplaysHaveTheirOwnWindowsAndNeverLookLikeSwitchRequests() {
        for index in 0..<Capture.maxFullDesktopDisplays {
            let id = Capture.extraDesktopWindowID(displayIndex: index)
            XCTAssertEqual(Capture.extraDesktopIndex(of: id), index)
            XCTAssertTrue(Capture.isDesktopWindow(id))
            XCTAssertFalse(Capture.isFullDesktopDisplaySelector(id))
            XCTAssertEqual(Capture.extraDesktopIndex(ofBundle: Capture.desktopBundleID(for: id)), index)
        }
        XCTAssertTrue(Capture.isDesktopWindow(Capture.fullDesktopWindowID))
        XCTAssertNil(Capture.extraDesktopIndex(of: Capture.fullDesktopWindowID))
        XCTAssertNil(Capture.extraDesktopIndex(ofBundle: Capture.fullDesktopBundleID))
        XCTAssertEqual(Capture.desktopBundleID(for: Capture.fullDesktopWindowID), Capture.fullDesktopBundleID)
        XCTAssertFalse(Capture.isDesktopWindow(0))
        XCTAssertFalse(Capture.isDesktopWindow(4242))
    }

    func testDisplayTitleAndThumbnailsKeepProportions() {
        let dell = RemoteDisplayTitle("DELL · U2723QE · 2560×1440")
        XCTAssertEqual(dell.name, "DELL · U2723QE")
        XCTAssertEqual(dell.resolution, "2560×1440")
        XCTAssertEqual(RemoteDisplayTitle("LG").name, "LG")
        XCTAssertEqual(RemoteDisplayTitle("LG").resolution, "")

        let sizes = RemoteDisplayTitle.thumbnailSizes(for: [dell.pixels, CGSize(width: 1920, height: 1080)])
        XCTAssertEqual(sizes, [CGSize(width: 213, height: 120), CGSize(width: 160, height: 90)])
        XCTAssertEqual(RemoteDisplayTitle.thumbnailSizes(for: [dell.pixels]), [CGSize(width: 178, height: 100)])
    }

    func testMembershipIgnoresOrderTitlesAndIcons() {
        let a = app("a", windows: [1, 2]), b = app("b", windows: [3])
        var renamed = app("a", windows: [2, 1], title: "other")
        renamed.icon_png_b64 = "x"
        XCTAssertEqual(RemoteAppSummary.membership(of: [a, b]), RemoteAppSummary.membership(of: [b, renamed]))
        XCTAssertNotEqual(RemoteAppSummary.membership(of: [a, b]), RemoteAppSummary.membership(of: [a]))
        XCTAssertNotEqual(RemoteAppSummary.membership(of: [a]), RemoteAppSummary.membership(of: [app("a", windows: [1])]))
    }

    func testSystemUIIsNotAnApp() {
        XCTAssertTrue(HostAppLibraryCatalog.isSystemUI(bundleID: "com.apple.dock", name: "程序坞"))
        XCTAssertTrue(HostAppLibraryCatalog.isSystemUI(bundleID: "com.apple.notificationcenterui", name: "通知中心"))
        XCTAssertTrue(HostAppLibraryCatalog.isSystemUI(bundleID: "com.example.agent", name: " "))
        XCTAssertFalse(HostAppLibraryCatalog.isSystemUI(bundleID: "com.apple.finder", name: "访达"))
        XCTAssertFalse(HostAppLibraryCatalog.isSystemUI(bundleID: "com.tencent.xinWeChat.WeChatAppEx", name: "小程序"))
    }

    func testListUpdatesKeepCardsInPlaceAndMarkNewApps() async throws {
        let session = makeSession()
        try await receive([desktop(), app("chrome", windows: [1]), app("com.apple.dock"), app("code", windows: [2])], in: session)
        XCTAssertEqual(session.runningApps.map(\.bundle_id), ["chrome", "code"])
        XCTAssertTrue(session.justOpenedApps.isEmpty)
        XCTAssertTrue(session.supportsMultiDisplay)
        XCTAssertEqual(session.remoteDisplays.count, 2)

        // The remote user switched to Code, opened Notes there and closed nothing.
        try await receive([desktop(), app("notes", windows: [3]), app("code", windows: [2]), app("chrome", windows: [1, 4])], in: session)
        XCTAssertEqual(session.runningApps.map(\.bundle_id), ["chrome", "code", "notes"])
        XCTAssertEqual(session.runningApps.first?.window_count, 2)
        XCTAssertEqual(session.justOpenedApps, ["notes-7"])

        try await receive([desktop(), app("notes", windows: [3]), app("code", windows: [2])], in: session)
        XCTAssertEqual(session.runningApps.map(\.bundle_id), ["code", "notes"])
    }

    func testOlderRemoteSideHasNoMultiDisplay() async throws {
        let session = makeSession()
        var old = desktop()
        old.multi_display = false
        try await receive([old], in: session)
        XCTAssertFalse(session.supportsMultiDisplay)
    }

    func testEachDisplayMapsToTheWindowShowingIt() async throws {
        let session = makeSession()
        try await receive([desktop()], in: session)
        let first = Capture.fullDesktopWindowID, second = first + 1
        XCTAssertNil(session.desktopWindow(showing: first))

        session.openedBundleIDs = [Capture.fullDesktopBundleID]
        XCTAssertEqual(session.desktopWindow(showing: first), first)
        XCTAssertNil(session.desktopWindow(showing: second))

        let extra = Capture.extraDesktopWindowID(displayIndex: 1)
        session.openedBundleIDs.insert(Capture.desktopBundleID(for: extra))
        XCTAssertEqual(session.desktopWindow(showing: second), extra)
        session.openedBundleIDs.remove(Capture.fullDesktopBundleID)
        XCTAssertNil(session.desktopWindow(showing: first))
        XCTAssertTrue(session.isFullDesktopOpen)
    }

    // MARK: Helpers

    private func app(_ bundleID: String, windows: [UInt32] = [], title: String = "w") -> RemoteAppSummary {
        RemoteAppSummary(
            bundle_id: bundleID, name: bundleID, pid: 7, window_count: UInt32(windows.count), icon_png_b64: nil,
            windows: windows.map { RemoteAppWindowBrief(window_id: $0, title: title) }
        )
    }

    private func desktop() -> RemoteAppSummary {
        var entry = app(Capture.fullDesktopBundleID)
        entry.windows = [
            RemoteAppWindowBrief(window_id: Capture.fullDesktopWindowID, title: "DELL U2723QE · 2560×1440", location_hint: "主屏"),
            RemoteAppWindowBrief(window_id: Capture.fullDesktopWindowID + 1, title: "LG 24MP88 · 1920×1080", location_hint: "副屏"),
        ]
        entry.multi_display = true
        return entry
    }

    private func makeSession() -> RemotePeerSession {
        // The default folder belongs to the installed app and is wiped on start.
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("openuu-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: cache) }
        let proxies = DockProxyManager(cacheRoot: cache)
        return RemotePeerSession(id: "test", sessionIndex: 0, alias: "Mac", target: "", dockProxyManager: proxies)
    }

    private func receive(_ apps: [RemoteAppSummary], in session: RemotePeerSession) async throws {
        let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(apps))
        let data = try JSONSerialization.data(withJSONObject: ["type": "list_apps_resp", "apps": list])
        session.bridge.onControlEvent?(try JSONDecoder().decode(ControlEventMessage.self, from: data))
        try await Task.sleep(for: .milliseconds(60))
    }
}
