import XCTest
@testable import OpenUUApp

@MainActor
final class DeviceMergeTests: XCTestCase {
    private let code = "123456789"
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "device-merge-tests-\(UUID().uuidString)"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    func testVerifiedConnectionsOverDifferentRoutesBecomeOneEntry() {
        let book = makeBook()
        let byCode = book.addOrUpdateDevice(alias: "书房", target: code, savedPassword: "old", groupTag: "家里", isFavorite: true)
        connect(book, byCode, id: "X", key: "K")
        let byIP = book.addOrUpdateDevice(alias: "", target: "100.64.0.8", savedPassword: "new")
        var merged: [String: String] = [:]
        book.onMerged = { removed, kept in removed.forEach { merged[$0] = kept } }

        let saved = connect(book, byIP, id: "X", key: "K")

        XCTAssertEqual(book.devices.count, 1)
        XCTAssertEqual(merged, [byCode.id: byIP.id])
        XCTAssertEqual(saved.id, byIP.id)
        XCTAssertEqual(saved.alias, "书房")
        XCTAssertEqual(saved.target, "100.64.0.8")
        XCTAssertEqual(saved.deviceCode, code)
        XCTAssertEqual(saved.groupTag, "家里")
        XCTAssertEqual(saved.savedPassword, "new")
        XCTAssertTrue(saved.isFavorite)
        XCTAssertEqual(makeBook().devices, book.devices)
    }

    func testReplacedAddressIsKeptInNotes() {
        let book = makeBook()
        connect(book, book.addOrUpdateDevice(alias: "", target: "100.64.0.8", savedPassword: ""), id: "X", key: "K")
        let saved = connect(book, book.addOrUpdateDevice(alias: "", target: code, savedPassword: ""), id: "X", key: "K")
        XCTAssertEqual(book.devices.count, 1)
        XCTAssertEqual(saved.notes, "100.64.0.8")
    }

    func testUnverifiedOrMismatchedPeersStaySeparate() {
        let book = makeBook()
        connect(book, book.addOrUpdateDevice(alias: "", target: code, savedPassword: "secret"), id: "X", key: "K")
        let unproven = connect(book, book.addOrUpdateDevice(alias: "", target: "10.0.0.2", savedPassword: ""), id: "X", key: "")
        let otherKey = connect(book, book.addOrUpdateDevice(alias: "", target: "10.0.0.3", savedPassword: ""), id: "X", key: "Z")
        book.syncFromTrustedPeers([peer(id: "X", key: "K")])

        XCTAssertEqual(book.devices.count, 3)
        for id in [unproven.id, otherKey.id] {
            XCTAssertEqual(book.devices.first { $0.id == id }?.savedPassword, "")
        }
    }

    func testSameNameIsNotEnough() {
        let book = makeBook()
        connect(book, book.addOrUpdateDevice(alias: "", target: "10.0.0.2", savedPassword: ""), id: "X", key: "K")
        connect(book, book.addOrUpdateDevice(alias: "", target: "10.0.0.3", savedPassword: ""), id: "Y", key: "L")
        XCTAssertEqual(book.devices.count, 2)
    }

    func testLegacyDuplicatesAreCleanedUpOnce() throws {
        try writeLegacy([
            legacy("a", target: code, id: "X"),
            legacy("b", target: "192.168.1.5", id: "X", alias: "书房"),
            legacy("c", target: "192.168.1.6", id: "Y"),
        ])
        let book = makeBook()
        XCTAssertEqual(book.devices.count, 3)
        book.syncFromTrustedPeers([peer(id: "X", key: "K")])

        XCTAssertEqual(Set(book.devices.map(\.id)), ["a", "c"])
        let kept = book.devices.first { $0.id == "a" }
        XCTAssertEqual(kept?.alias, "书房")
        XCTAssertEqual(kept?.target, code)
        XCTAssertEqual(kept?.notes, "192.168.1.5")
    }

    func testLegacyAddressesAloneWaitForAVerifiedConnection() throws {
        try writeLegacy([legacy("a", target: "192.168.1.5", id: "X"), legacy("b", target: "100.64.0.8", id: "X")])
        let book = makeBook()
        book.syncFromTrustedPeers([peer(id: "X", key: "K")])
        XCTAssertEqual(book.devices.count, 2)

        connect(book, book.devices.first { $0.id == "b" }!, id: "X", key: "K")
        XCTAssertEqual(book.devices.map(\.id), ["b"])
    }

    func testEntryWithALiveSessionIsNotMergedAway() {
        let book = makeBook()
        let first = book.addOrUpdateDevice(alias: "", target: code, savedPassword: "")
        connect(book, first, id: "X", key: "K")
        let second = book.addOrUpdateDevice(alias: "", target: "10.0.0.2", savedPassword: "")
        book.isInUse = { $0 == first.id || $0 == second.id }
        connect(book, second, id: "X", key: "K")
        XCTAssertEqual(book.devices.count, 2)

        book.isInUse = { $0 == first.id }
        book.syncFromTrustedPeers([peer(id: "X", key: "K")])
        XCTAssertEqual(book.devices.map(\.id), [first.id])
    }

    func testReassignedAddressDoesNotCarryTheOldIdentity() {
        let book = makeBook()
        let office = book.addOrUpdateDevice(alias: "办公室", target: code, savedPassword: "")
        connect(book, office, id: "Y", key: "L")
        let home = book.addOrUpdateDevice(alias: "书房", target: "192.168.1.5", savedPassword: "")
        connect(book, home, id: "X", key: "K")

        let saved = connect(book, home, id: "Y", key: "L")
        XCTAssertEqual(book.devices.count, 1)
        XCTAssertEqual(saved.alias, "办公室")
        XCTAssertEqual(saved.deviceCode, code)
    }

    func testEditedAddressMustBeVerifiedAgain() {
        let book = makeBook()
        let first = book.addOrUpdateDevice(alias: "", target: code, savedPassword: "")
        connect(book, first, id: "X", key: "K")
        let second = book.addOrUpdateDevice(alias: "", target: "10.0.0.2", savedPassword: "")
        book.isInUse = { $0 == first.id }
        connect(book, second, id: "X", key: "K")
        book.isInUse = { _ in false }

        book.addOrUpdateDevice(id: second.id, alias: "", target: "10.0.0.9", savedPassword: "")
        book.syncFromTrustedPeers([peer(id: "X", key: "K")])
        XCTAssertEqual(book.devices.count, 2)
    }

    func testDiscoveredDeviceGetsSavedPasswordOnlyWithTheSameKeyOrTarget() {
        let book = makeBook()
        let saved = connect(
            book,
            book.addOrUpdateDevice(alias: "书房", target: "192.168.1.8", savedPassword: "secret", groupTag: "家里", isFavorite: true, notes: "备注"),
            id: "X", key: "K"
        )

        // 设备码换了入口，但公钥对得上：原样使用，什么都不改。
        XCTAssertEqual(book.deviceForDiscovered(name: "Mac mini", endpointID: "K", target: code, port: 40000), saved)
        // 没有公钥时，目标完全相同才算同一条。
        XCTAssertEqual(book.deviceForDiscovered(name: "Mac mini", endpointID: "", target: "192.168.1.8", port: 39481), saved)

        let stranger = book.deviceForDiscovered(name: "Other", endpointID: "Z", target: code, port: 39481)
        XCTAssertNotEqual(stranger.id, saved.id)
        XCTAssertEqual(stranger.savedPassword, "")
        XCTAssertEqual(book.devices.first { $0.id == saved.id }, saved)
        // 再点一次还是同一条，不会越点越多。
        XCTAssertEqual(book.deviceForDiscovered(name: "Other", endpointID: "Z", target: code, port: 39481).id, stranger.id)
        XCTAssertEqual(book.devices.count, 2)
    }

    func testDiscoveredDeviceClaimingAKnownCodeGetsNoPassword() {
        let book = makeBook()
        let saved = connect(book, book.addOrUpdateDevice(alias: "", target: code, savedPassword: "secret"), id: "X", key: "K")
        connect(book, book.addOrUpdateDevice(id: saved.id, alias: "", target: "192.168.1.8", savedPassword: "secret"), id: "X", key: "K")

        let stranger = book.deviceForDiscovered(name: "Other", endpointID: "Z", target: code, port: 39481)

        XCTAssertEqual(book.devices.first { $0.id == saved.id }?.deviceCode, code)
        XCTAssertNotEqual(stranger.id, saved.id)
        XCTAssertEqual(stranger.savedPassword, "")
        XCTAssertEqual(book.devices.first { $0.id == saved.id }?.remoteKey, "K")
    }

    func testAnotherHostUsingAKnownCodeDoesNotTakeOverTheEntry() {
        let book = makeBook()
        let saved = connect(book, book.addOrUpdateDevice(alias: "", target: code, savedPassword: "secret"), id: "X", key: "K")
        connect(book, book.addOrUpdateDevice(id: saved.id, alias: "", target: "192.168.1.8", savedPassword: "secret"), id: "X", key: "K")

        let other = book.recordConnectedHost(
            existingID: nil, remoteName: "Other", remoteDeviceID: "Y", remoteKey: "Z", target: code, port: 39481
        )
        XCTAssertNotEqual(other.id, saved.id)
        XCTAssertEqual(other.savedPassword, "")
        XCTAssertEqual(book.devices.first { $0.id == saved.id }?.remoteKey, "K")
    }

    func testConnectingKeepsTheSavedPassword() {
        let book = makeBook()
        let saved = connect(book, book.addOrUpdateDevice(alias: "", target: code, savedPassword: "secret"), id: "X", key: "K")
        XCTAssertEqual(saved.savedPassword, "secret")
    }

    func testQuickPasswordBelongsToItsTarget() {
        var quick = QuickPassword()
        quick.targetChanged(savedPassword: "saved-a")
        quick.targetChanged(savedPassword: nil)
        XCTAssertEqual(quick.value, "")

        // 输入框把填好的密码原样写回来，不算用户输入。
        quick.targetChanged(savedPassword: "saved-b")
        quick.type("saved-b")
        quick.targetChanged(savedPassword: nil)
        XCTAssertEqual(quick.value, "")

        quick.type("typed")
        quick.targetChanged(savedPassword: "saved-a")
        XCTAssertEqual(quick.value, "typed")
        quick.reset()
        XCTAssertEqual(quick.value, "")
    }

    private func makeBook() -> DeviceBookStore {
        DeviceBookStore(directory: directory, defaults: defaults)
    }

    @discardableResult
    private func connect(_ book: DeviceBookStore, _ device: ManagedRemoteDevice, id: String, key: String) -> ManagedRemoteDevice {
        book.recordConnectedHost(
            existingID: device.id, remoteName: "Mac mini", remoteDeviceID: id, remoteKey: key,
            target: device.target, port: device.port
        )
    }

    private func peer(id: String, key: String) -> TrustedPeerModel {
        TrustedPeerModel(
            device_id: id, device_name: "Mac mini", cert_fingerprint: "", endpoint_id: key, device_code: code,
            last_relay_url: "", last_ticket: "", last_connected_ms: 1, allow_inbound: false, allow_auto_unlock: false
        )
    }

    /// 旧版本写出的 JSON，没有 remoteKey 字段。
    private func legacy(_ entry: String, target: String, id: String, alias: String = "Mac mini") -> [String: Any] {
        [
            "id": entry, "alias": alias, "target": target, "port": 39481, "savedPassword": "", "groupTag": "常用",
            "isFavorite": false, "remoteDeviceID": id, "deviceCode": "", "notes": "", "lastConnectedMs": 1,
        ]
    }

    private func writeLegacy(_ entries: [[String: Any]]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: entries)
            .write(to: directory.appendingPathComponent("device_book.json"))
    }
}
