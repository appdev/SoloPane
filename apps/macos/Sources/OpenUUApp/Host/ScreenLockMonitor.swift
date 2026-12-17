import CoreGraphics
import Foundation

/// Observes the current macOS console session lock state via `CGSessionCopyCurrentDictionary`
/// and `DistributedNotificationCenter` (`com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`).
@MainActor
final class ScreenLockMonitor {
    private(set) var isScreenLocked: Bool = ScreenLockMonitor.querySessionLocked()
    var onLockStateChanged: ((Bool) -> Void)?

    nonisolated(unsafe) private var lockObserver: NSObjectProtocol?
    nonisolated(unsafe) private var unlockObserver: NSObjectProtocol?

    init() {
        startObserving()
    }

    func refreshNow() -> Bool {
        let locked = Self.querySessionLocked()
        if locked != isScreenLocked {
            isScreenLocked = locked
            onLockStateChanged?(locked)
        }
        return locked
    }

    nonisolated static func querySessionLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let flag = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return flag.boolValue
        }
        return false
    }

    private func startObserving() {
        let center = DistributedNotificationCenter.default()
        lockObserver = center.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.isScreenLocked {
                    self.isScreenLocked = true
                    self.onLockStateChanged?(true)
                }
            }
        }
        unlockObserver = center.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isScreenLocked {
                    self.isScreenLocked = false
                    self.onLockStateChanged?(false)
                }
            }
        }
    }

    deinit {
        let center = DistributedNotificationCenter.default()
        if let o = lockObserver { center.removeObserver(o) }
        if let o = unlockObserver { center.removeObserver(o) }
    }
}
