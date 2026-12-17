import AppKit

@main
enum RemoteIconCacheTests {
    private static func icon(_ pixels: Int, alpha: UInt8 = 255) -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = NSSize(width: 32, height: 32)
        bitmap.bitmapData![3] = alpha
        return bitmap.representation(using: .png, properties: [:])!
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let day: TimeInterval = 86400
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let png = Data(repeating: 42, count: 4096)
        let replacement = Data(repeating: 7, count: 4096)
        let cache = RemoteIconCache(directory: root)
        let bundle = "../../app"
        _ = await cache.refresh(peer: "one", received: [bundle: png], missing: [], now: start)
        _ = await cache.refresh(peer: "two", received: [bundle: replacement], missing: [], now: start)
        let restarted = RemoteIconCache(directory: root)
        let first = await restarted.refresh(peer: "one", received: [:], missing: [bundle], now: start)
        let second = await restarted.refresh(peer: "two", received: [:], missing: [bundle], now: start)
        precondition(first[bundle] == png && second[bundle] == replacement)
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        precondition(files.count == 2 && files.allSatisfy { $0.pathExtension == "icon" })

        let later = start.addingTimeInterval(29 * day)
        _ = await restarted.refresh(peer: "one", received: [bundle: replacement], missing: [], now: later)
        let changed = await restarted.refresh(peer: "one", received: [:], missing: [bundle], now: later)
        precondition(changed[bundle] == replacement)
        await restarted.recordUse(peer: "two", bundle: bundle, png: nil, now: later)
        let expiry = start.addingTimeInterval(30 * day)
        let cold = await restarted.refresh(peer: "one", received: [:], missing: [bundle], now: expiry)
        let active = await restarted.refresh(peer: "two", received: [:], missing: [bundle], now: expiry)
        precondition(cold.isEmpty && active[bundle] == replacement)

        let dir = root.appendingPathComponent("bounded")
        let bounded = RemoteIconCache(directory: dir, limit: 18000, target: 9000)
        for _ in 0..<3 {
            await bounded.recordUse(peer: "a", bundle: "old", png: png, now: start)
        }
        let recent = start.addingTimeInterval(21 * day)
        for bundle in ["recent", "hot", "hot"] {
            await bounded.recordUse(peer: "a", bundle: bundle, png: png, now: recent)
        }
        for _ in 0..<8 {
            _ = await bounded.refresh(peer: "a", received: ["listed": png], missing: [], now: recent)
        }
        let before = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(before.count == 4)
        _ = await bounded.refresh(peer: "b", received: ["extra": png], missing: [], now: recent)
        let survivors = await bounded.refresh(peer: "a", received: [:], missing: ["old", "recent", "hot", "listed"], now: recent)
        precondition(Set(survivors.keys) == ["recent", "hot"])
        let remaining = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let bytes = try remaining.reduce(0) { try $0 + Data(contentsOf: $1).count }
        precondition(remaining.count == 2 && bytes <= 9000)
        try Data([0]).write(to: remaining[0])
        let recovered = await bounded.refresh(peer: "a", received: [:], missing: ["recent", "hot"], now: recent)
        precondition(recovered.count == 1)
        try fm.removeItem(at: dir)
        await bounded.recordUse(peer: "a", bundle: "hot", png: png, now: recent)
        let rebuilt = await bounded.refresh(peer: "a", received: [:], missing: ["hot"], now: recent)
        precondition(rebuilt["hot"] == png)

        // Two older uses still beat one newer use before a half-life passes.
        await bounded.recordUse(peer: "a", bundle: "hot", png: png, now: recent)
        for n in 1...4 {
            await bounded.recordUse(peer: "a", bundle: "app\(n)", png: png, now: recent.addingTimeInterval(Double(n) * day))
        }
        let kept = await bounded.refresh(peer: "a", received: [:], missing: ["hot", "app1", "app2", "app3", "app4"], now: recent.addingTimeInterval(4 * day))
        precondition(Set(kept.keys) == ["hot", "app4"])
        let oversized = Data(repeating: 0, count: 18001)
        _ = await bounded.refresh(peer: "a", received: ["hot": oversized], missing: [], now: later)
        let unchanged = await bounded.refresh(peer: "a", received: [:], missing: ["hot"], now: later)
        precondition(unchanged["hot"] == png)
        let small = icon(32), large = icon(128)
        precondition(RemoteIconCache.preferred(small, over: large) == large)
        precondition(RemoteIconCache.preferred(large, over: small) == large)
        let icons = root.appendingPathComponent("resolution")
        let initial = RemoteIconCache(directory: icons)
        _ = await initial.refresh(peer: "mac", received: ["app": small], missing: [])
        let upgrade = await initial.refresh(peer: "mac", received: ["app": large], missing: [])
        precondition(upgrade["app"] == large)
        let reconnect = RemoteIconCache(directory: icons)
        let compact = await reconnect.refresh(peer: "mac", received: ["app": small], missing: [])
        precondition(compact["app"] == large)
        await reconnect.recordUse(peer: "mac", bundle: "app", png: small)
        let afterFocus = await reconnect.refresh(peer: "mac", received: [:], missing: ["app"])
        precondition(afterFocus["app"] == large)
        let changedIcon = icon(128, alpha: 64)
        precondition(changedIcon != large)
        // The desktop starts with a local symbol, then receives compact and native host icons.
        let desktop = RemoteIconCache.preferred(changedIcon, over: large)
        precondition(desktop == changedIcon)
        precondition(RemoteIconCache.preferred(small, over: desktop) == changedIcon)
        _ = await reconnect.refresh(peer: "mac", received: ["app": changedIcon], missing: [])
        await reconnect.recordUse(peer: "mac", bundle: "app", png: large)
        let afterUpdate = await reconnect.refresh(peer: "mac", received: [:], missing: ["app"])
        precondition(afterUpdate["app"] == changedIcon)
        _ = await reconnect.refresh(peer: "mac", received: ["other": large], missing: [])
        let coldCache = RemoteIconCache(directory: icons)
        let mixed = await coldCache.refresh(peer: "mac", received: ["app": small], missing: ["other"])
        precondition(mixed["app"] == changedIcon && mixed["other"] == large)
        let empty = await coldCache.refresh(peer: "mac", received: ["app": Data()], missing: [])
        precondition(empty["app"] == changedIcon)
        print("Remote icon cache persistence, isolation, expiry, decay, capacity, recovery and resolution passed")
    }
}
