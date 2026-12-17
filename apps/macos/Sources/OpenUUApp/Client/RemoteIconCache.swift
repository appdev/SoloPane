import CryptoKit
import Foundation
import ImageIO

/// Shared across sessions. Each file includes its own usage history so pruning
/// by the OS cannot leave a separate on-disk index out of sync.
actor RemoteIconCache {
    static let shared = RemoteIconCache(directory: URL.cachesDirectory
        .appendingPathComponent("ren.onekb.openuu/RemoteIcons", isDirectory: true))

    private struct Usage: Codable {
        var lastUse: Date
        var hits: Double = 0

        func score(at now: Date) -> Double {
            hits * exp2(-max(0, now.timeIntervalSince(lastUse)) / (7 * 86400))
        }
    }

    private struct Entry: Codable {
        let png: Data
        var usage: Usage
    }

    private let directory: URL
    private let limit: Int
    private let target: Int
    private var index: [URL: (usage: Usage, bytes: Int)] = [:]
    private var total = 0
    private var loaded = false

    init(directory: URL, limit: Int = 32 * 1024 * 1024, target: Int = 24 * 1024 * 1024) {
        precondition(0 < target && target <= limit)
        self.directory = directory
        self.limit = limit
        self.target = target
    }

    // Compare the source pixels before the Dock compositor scales both icons to 512×512.
    private static func resolution(_ png: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return 0 }
        return min(width, height)
    }

    static func preferred(_ incoming: Data, over current: Data?) -> Data {
        guard let current, incoming != current else { return incoming }
        return resolution(current) > resolution(incoming) ? current : incoming
    }

    private func file(_ peer: String, _ bundle: String) -> URL {
        let key = Data("\(peer.utf8.count):\(peer)\(bundle)".utf8)
        let hash = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".icon")
    }

    private func read(_ url: URL) -> Entry? {
        guard let data = try? Data(contentsOf: url),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              !entry.png.isEmpty, entry.usage.hits.isFinite else { return nil }
        return entry
    }

    private func remove(_ url: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  (try? fm.removeItem(at: url)) != nil else { return }
        }
        total -= index.removeValue(forKey: url)?.bytes ?? 0
    }

    private func prepare(at now: Date, requested: Set<URL>) throws -> [URL: Data] {
        var scanned: [URL: Data] = [:]
        if !loaded || !FileManager.default.fileExists(atPath: directory.path) {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            index.removeAll()
            total = 0
            for url in files where url.pathExtension == "icon" {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, let size = values.fileSize else { continue }
                guard size <= limit, let entry = read(url) else {
                    remove(url)
                    continue
                }
                // Enumeration can resolve /var to /private/var. Keep lookup URLs consistent.
                let key = directory.appendingPathComponent(url.lastPathComponent)
                index[key] = (entry.usage, size)
                if requested.contains(key) { scanned[key] = entry.png }
                total += size
            }
            loaded = true
        }
        for (url, item) in index where now.timeIntervalSince(item.usage.lastUse) >= 30 * 86400 {
            remove(url)
        }
        trim(at: now)
        return scanned
    }

    private func trim(at now: Date) {
        guard total > limit else { return }
        let victims = index.sorted {
            let a = $0.value.usage, b = $1.value.usage
            return (a.score(at: now), a.lastUse) < (b.score(at: now), b.lastUse)
        }
        for (url, _) in victims {
            if total <= target { break }
            remove(url)
        }
    }

    private func save(_ entry: Entry, to url: URL, at now: Date) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(entry), data.count <= limit,
              (try? data.write(to: url, options: .atomic)) != nil else { return }
        total += data.count - (index[url]?.bytes ?? 0)
        index[url] = (entry.usage, data.count)
        trim(at: now)
    }

    // Listing apps does not count as using them.
    func refresh(peer: String, received: [String: Data], missing: Set<String>, now: Date = Date()) -> [String: Data] {
        guard !peer.isEmpty else { return received }
        let urls = Dictionary(uniqueKeysWithValues: missing.union(received.keys).map { ($0, file(peer, $0)) })
        guard let scanned = try? prepare(at: now, requested: Set(urls.values)) else { return received }
        var resolved = received
        for (bundle, url) in urls {
            let existing = index[url] == nil ? nil : (scanned[url] ?? read(url)?.png)
            guard let png = received[bundle], !png.isEmpty, png.count <= limit else {
                if let existing { resolved[bundle] = existing }
                else if index[url] != nil { remove(url) }
                continue
            }
            if let existing, Self.preferred(png, over: existing) == existing {
                resolved[bundle] = existing
                continue
            }
            let usage = index[url]?.usage ?? Usage(lastUse: now)
            save(Entry(png: png, usage: usage), to: url, at: now)
        }
        return resolved
    }

    func recordUse(peer: String, bundle: String, png: Data?, now: Date = Date()) {
        guard !peer.isEmpty else { return }
        let url = file(peer, bundle)
        guard let scanned = try? prepare(at: now, requested: [url]) else { return }
        let existing = index[url] == nil ? nil : (scanned[url] ?? read(url)?.png)
        // A delayed usage event must not undo a newer refresh at equal resolution.
        let bytes = existing.map { Self.preferred($0, over: png) } ?? png
        guard let bytes, !bytes.isEmpty, bytes.count <= limit else { return }
        let hits = index[url]?.usage.score(at: now) ?? 0
        save(Entry(png: bytes, usage: Usage(lastUse: now, hits: hits + 1)), to: url, at: now)
    }
}
