import DInference

/// A separate lifetime from the runtime's queue: finished jobs do not accumulate in the scheduler.
actor RunCompletion {
    private var retry: InferenceExecutionPlan?
    private var retryInvalidated = false
    private var result: RunOutcome?
    private var executionRecord: InferenceExecutionRecord?
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []

    func record(_ value: InferenceExecutionRecord) { executionRecord = value }
    func record() -> InferenceExecutionRecord? { executionRecord }

    func offerPressureRetry(_ value: InferenceExecutionPlan) { if !retryInvalidated { retry = value } }
    func pressureRetry() -> InferenceExecutionPlan? {
        result == .failed(.memoryPressureStopped) && !retryInvalidated ? retry : nil
    }
    func invalidatePressureRetry() { retryInvalidated = true; retry = nil }
    func consumePressureRetry() throws {
        try Task.checkCancellation()
        guard pressureRetry() != nil else { throw InferenceFailure.duplicateRun }
        invalidatePressureRetry()
    }

    func wait() async -> RunOutcome {
        if let result { return result }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func resolve(_ outcome: RunOutcome) {
        guard result == nil else { return }
        result = outcome
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: outcome) }
    }
}
