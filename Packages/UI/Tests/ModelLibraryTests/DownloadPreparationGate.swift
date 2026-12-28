import DTestSupport
import Synchronization

/// Intentionally ignores cancellation until released, proving the owner drains
/// a late validator instead of dispatching another heavy operation early.
actor DownloadPreparationGate {
    private var opened = false
    private(set) var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let cancelled = Mutex(false)

    func enter() async {
        entered = true
        await withTaskCancellationHandler {
            if !opened { await withCheckedContinuation { waiters.append($0) } }
        } onCancel: {
            self.cancelled.withLock { $0 = true }
        }
    }

    func waitForCancellation() async throws {
        do {
            try await waitForTestState(.seconds(5)) { self.cancelled.withLock { $0 } }
        } catch {
            open()
            throw error
        }
    }
    func open() { opened = true; let pending = waiters; waiters = []; for waiter in pending { waiter.resume() } }
}
