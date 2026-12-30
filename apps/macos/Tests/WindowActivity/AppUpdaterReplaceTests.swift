import XCTest
@testable import OpenUUApp

/// 真的跑一遍替换脚本，确认更新失败时旧版还在。
final class AppUpdaterReplaceTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        // 路径里带空格和单引号，顺便检查转义
        root = fm.temporaryDirectory.appendingPathComponent("updater it's \(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private func makeApp(_ name: String, version: String) throws {
        let dir = root.appendingPathComponent("\(name)/Contents/MacOS")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try version.write(to: dir.appendingPathComponent("app"), atomically: true, encoding: .utf8)
    }

    private func installedVersion() -> String? {
        try? String(contentsOf: root.appendingPathComponent("Target.app/Contents/MacOS/app"), encoding: .utf8)
    }

    /// `prelude` 用来在脚本里替换命令，模拟某一步失败。
    private func runReplace(prelude: String = "") throws {
        let script = AppUpdater.replaceAppScript(
            source: root.appendingPathComponent("New.app").path,
            stage: root.appendingPathComponent(".Stage.app").path,
            backup: root.appendingPathComponent(".Backup.app").path,
            target: root.appendingPathComponent("Target.app").path
        )
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", prelude + "\n" + script]
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
    }

    private func assertNoLeftovers(line: UInt = #line) {
        for name in [".Stage.app", ".Backup.app"] {
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(name).path), name, line: line)
        }
    }

    func testReplacesOldApp() throws {
        try makeApp("New.app", version: "new")
        try makeApp("Target.app", version: "old")
        try runReplace()
        XCTAssertEqual(installedVersion(), "new")
        assertNoLeftovers()
    }

    func testInstallsWhenTargetIsMissing() throws {
        try makeApp("New.app", version: "new")
        try runReplace()
        XCTAssertEqual(installedVersion(), "new")
        assertNoLeftovers()
    }

    func testKeepsOldAppWhenCopyFails() throws {
        try makeApp("Target.app", version: "old")
        try runReplace()
        XCTAssertEqual(installedVersion(), "old")
        assertNoLeftovers()
    }

    func testKeepsOldAppWhenNewBundleIsIncomplete() throws {
        try fm.createDirectory(at: root.appendingPathComponent("New.app/Contents"), withIntermediateDirectories: true)
        try makeApp("Target.app", version: "old")
        try runReplace()
        XCTAssertEqual(installedVersion(), "old")
        assertNoLeftovers()
    }

    func testRestoresOldAppWhenSwapFails() throws {
        try makeApp("New.app", version: "new")
        try makeApp("Target.app", version: "old")
        try runReplace(prelude: "mv() { case \"$1\" in *.Stage.app) return 1 ;; esac; /bin/mv \"$@\"; }")
        XCTAssertEqual(installedVersion(), "old")
        assertNoLeftovers()
    }

    func testKeepsOldAppWhenItCannotBeMovedAside() throws {
        try makeApp("New.app", version: "new")
        try makeApp("Target.app", version: "old")
        try runReplace(prelude: "mv() { return 1; }")
        XCTAssertEqual(installedVersion(), "old")
        assertNoLeftovers()
    }
}
