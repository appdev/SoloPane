import Foundation

// 设备簿用到的几个类型，原本在依赖核心库的 OpenUUBridge.swift 里，这里只留需要的字段。
enum OpenUUConstants {
    static let defaultPort: UInt16 = 39481
}

struct TrustedPeerModel {
    let device_id: String
    let device_name: String
    let endpoint_id: String
    let device_code: String
    let last_ticket: String
    let last_connected_ms: UInt64
}

struct DeviceProbeQueryModel {
    let id: String
    let target: String
    let endpoint_id: String
}

struct DeviceProbeResultModel {
    let id: String
    let online: Bool
    let via: String
}

@main
@MainActor
struct DeviceBookTests {
    static let code = "123456789"
    static var failures = 0

    static func check(_ ok: Bool, _ name: String) {
        print(ok ? "PASS" : "FAIL", name)
        if !ok { failures += 1 }
    }

    /// 一台已验证过公钥 K、按 IP 保存、设备码已知的设备。
    static func bookWithSavedDevice() -> (DeviceBookStore, ManagedRemoteDevice) {
        UserDefaults.standard.removeObject(forKey: "openuu.mobile.deviceBook.v1")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("device-book-\(UUID().uuidString)")
        let book = DeviceBookStore(appSupportDir: dir)
        let created = book.addOrUpdateDevice(alias: "书房", target: code, savedPassword: "secret")
        book.addOrUpdateDevice(
            id: created.id, alias: "书房", target: "192.168.1.8", savedPassword: "secret",
            groupTag: "家里", isFavorite: true, notes: "备注"
        )
        let saved = book.recordConnectedHost(
            remoteName: "Mac mini", remoteDeviceID: "X", remoteKey: "K",
            target: "192.168.1.8", port: OpenUUConstants.defaultPort, passwordUsed: ""
        )
        return (book, saved)
    }

    static func main() {
        check(DeviceBookStore.discoveredTarget(code: "123 456 789", endpointID: "K", ip: "10.0.0.2") == code, "device code comes first")
        check(DeviceBookStore.discoveredTarget(code: "", endpointID: "K", ip: "10.0.0.2") == "K", "then the key")
        check(DeviceBookStore.discoveredTarget(code: "", endpointID: "", ip: "10.0.0.2") == "10.0.0.2", "then the address")

        var (book, saved) = bookWithSavedDevice()
        check(saved.deviceCode == code && saved.savedPassword == "secret", "saved device keeps its code and password")
        check(book.savedDevice(endpointID: "K", target: code) == saved, "same key matches")
        check(book.savedDevice(endpointID: "", target: "192.168.1.8") == saved, "same target matches")
        check(book.savedDevice(endpointID: "Z", target: code) == nil, "a known code with another key does not match")

        check(book.saveDiscovered(name: "Mac mini", endpointID: "K", target: code, port: 40000) == saved, "saving a known device changes nothing")
        let stranger = book.saveDiscovered(name: "Other", endpointID: "Z", target: code, port: 39481)
        check(stranger.id != saved.id && stranger.savedPassword.isEmpty, "a stranger is saved without a password")
        check(book.devices.contains(saved), "saving a stranger leaves the known device alone")
        check(book.saveDiscovered(name: "Other", endpointID: "Z", target: code, port: 39481).id == stranger.id, "a stranger is only saved once")

        (book, saved) = bookWithSavedDevice()
        let connected = book.recordConnectedHost(
            remoteName: "Other", remoteDeviceID: "X", remoteKey: "Z",
            target: code, port: 39481, passwordUsed: ""
        )
        check(connected.id != saved.id && connected.savedPassword.isEmpty, "another host with a known code gets its own entry")
        check(book.devices.contains(saved), "another host does not take over the known device")

        (book, saved) = bookWithSavedDevice()
        let same = book.recordConnectedHost(
            remoteName: "Mac mini", remoteDeviceID: "X", remoteKey: "K",
            target: code, port: 39481, passwordUsed: ""
        )
        check(same.id == saved.id && same.savedPassword == "secret", "the same host by code stays one entry")

        exit(failures == 0 ? 0 : 1)
    }
}
