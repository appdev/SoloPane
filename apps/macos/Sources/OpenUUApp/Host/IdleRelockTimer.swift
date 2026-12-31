import Foundation

/// 远程窗口全部关掉一段时间后触发，用来把自动解锁的屏幕锁回去。
@MainActor
final class IdleRelockTimer {
    private let closeDelay: Duration
    private let openDelay: Duration
    private let onExpired: () -> Void
    private var task: Task<Void, Never>?

    /// - closeDelay: 关窗后留的时间，换个应用打开时不用重新解锁。
    /// - openDelay: 等新窗口出现的时间，应用冷启动会比较慢。
    init(closeDelay: Duration = .seconds(10), openDelay: Duration = .seconds(30), onExpired: @escaping () -> Void) {
        self.closeDelay = closeDelay
        self.openDelay = openDelay
        self.onExpired = onExpired
    }

    func windowCountChanged(_ count: Int) {
        if count > 0 {
            cancel()
        } else if task == nil {
            start(after: closeDelay)
        }
    }

    func waitForWindow() { start(after: openDelay) }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private func start(after delay: Duration) {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.onExpired()
        }
    }
}
