import AppKit
import XCTest
@testable import OpenUUApp

final class ClipboardPasteTests: XCTestCase {
    func testClipboardActivationRetriesOnceAndStopsOnTimeout() {
        var retries = 0
        XCTAssertTrue(InputInjector.waitForClipboardActivation(isActive: { true }, retry: { retries += 1 }))
        XCTAssertEqual(retries, 0)

        XCTAssertTrue(InputInjector.waitForClipboardActivation(isActive: { retries > 0 }, retry: { retries += 1 }))
        XCTAssertEqual(retries, 1)

        retries = 0
        XCTAssertFalse(InputInjector.waitForClipboardActivation(isActive: { false }, retry: { retries += 1 }))
        XCTAssertEqual(retries, 1)
    }

    @MainActor
    func testRemoteCopySuppressionExpires() async throws {
        _ = NSApplication.shared
        let client = DockProxyIPCClient(socketPath: "", appKey: "test", generation: 1)
        let view = ProxyInteractiveView(bridge: IPCProxyInputSink(client: client), renderer: VideoDisplayRenderer())
        XCTAssertTrue(view.shouldPushClipboardBeforePaste())
        view.noteRemoteCopyIssued()
        XCTAssertFalse(view.shouldPushClipboardBeforePaste())
        try await Task.sleep(for: .milliseconds(2050))
        XCTAssertTrue(view.shouldPushClipboardBeforePaste())
    }

    func testPasteWaitsForFileAndCommitPastOldTimeout() {
        let injector = InputInjector()
        let commit = injector.beginPendingClipboardCommit()
        injector.noteClipboardFileTransferStarted(blobID: "test")
        let start = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) {
            commit.complete()
            commit.complete()
            injector.noteClipboardFileTransferFinished(blobID: "test")
        }
        injector.waitForPaste()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertGreaterThanOrEqual(elapsed, 0.307)
        XCTAssertLessThan(elapsed, 1)
    }

    @MainActor
    func testClipboardPushAndRemoteApplyDoNotEcho() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sync = ClipboardSyncManager(pasteboard: board)
        var sent: [String] = []
        sync.onSendText = { _, text in sent.append(text) }
        sync.start()
        defer { sync.stop() }

        board.clearContents()
        board.setString("local", forType: .string)
        await sync.syncNowIfChanged()
        await sync.applyRemoteClipboard(hash: "remote", clipKind: 0, text: "incoming",
                                        mimeType: "text/plain", imageBase64: nil)
        XCTAssertEqual(board.string(forType: .string), "incoming")
        await sync.syncNowIfChanged()
        XCTAssertEqual(sent, ["local"])
    }
}
