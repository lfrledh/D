/// Only linked by test targets. A deadline bounds a stalled fixture, not normal progress.
/// Checking first permits a synchronous transition; a final check covers the last poll.
public struct TestStateTimeout: Error, CustomStringConvertible {
    public let description: String
}

public func waitForTestState(
    _ timeout: Duration, poll: Duration = .milliseconds(5),
    file: StaticString = #fileID, line: UInt = #line,
    // Tests holding an execution gate must record the failure and continue to their
    // release/drain path. Other tests throw at the call site.
    onTimeout: (TestStateTimeout) throws -> Void = { throw $0 },
    isolation: isolated (any Actor)? = #isolation,
    until observed: () async throws -> Bool
) async throws {
    precondition(poll > .zero && timeout >= .zero)
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while true {
        try Task.checkCancellation()
        if try await observed() { return }
        let now = clock.now
        guard now < deadline else {
            return try onTimeout(TestStateTimeout(description: "\(file):\(line) — condition unmet after \(timeout)"))
        }
        try await clock.sleep(until: min(deadline, now + poll))
    }
}

/// A slow test transport never answers by itself. Cancellation terminates the
/// suspended iterator immediately. Its deadline is a fixture error, not a
/// synthetic cancellation, a network response or a successful preparation.
public func waitForTestCancellation(
    within timeout: Duration, file: StaticString = #fileID, line: UInt = #line
) async throws {
    try Task.checkCancellation()
    let (signal, continuation) = AsyncStream<Void>.makeStream()
    let watchdog = Task {
        try await ContinuousClock().sleep(for: timeout)
        continuation.finish()
    }
    defer { watchdog.cancel() }
    for await _ in signal {}
    try Task.checkCancellation()
    throw TestStateTimeout(description: "\(file):\(line) — missing cancellation after \(timeout)")
}
