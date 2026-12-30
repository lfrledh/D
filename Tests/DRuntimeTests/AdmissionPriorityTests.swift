import DInference
import DRuntime
import Foundation
import Testing

@Suite("Background admission", .timeLimit(.minutes(1)))
struct AdmissionPriorityTests {
    private func background() -> InferenceRequest {
        let original = request()
        return .init(id: original.id, model: original.model, input: original.input, priority: .background)
    }
    @Test func privateRootCannotRetireAnUnconfirmedWorker() async throws {
        let input = request()
        let failure = InferenceFailure.resourceCleanupUnconfirmed("owned group still uncertain")
        let child = ControlledBackend(plans: [input.id: TestPlan(failure: failure)])
        let scheduler = try runtime([ControlledBackend()])
        let quarantine = try await scheduler.workspace(backends: [child])
        let independent = try await scheduler.workspace(backends: [ControlledBackend()])
        let run = try await quarantine.submit(input, backendID: "controlled")
        #expect(await run.outcome() == .failed(failure))
        await #expect(throws: InferenceFailure.self) { try await quarantine.finish() }
        try await independent.finish()
    }

    @Test func privateBackendSharesAdmissionButNeverFallsBackToProject() async throws {
        let pause = TestGate(), a = request(), b = request()
        let parent = ControlledBackend(plans: [a.id: TestPlan(releaseGate: pause)])
        let child = ControlledBackend()
        let scheduler = try runtime([parent])
        await #expect(throws: InferenceFailure.self) {
            _ = try await scheduler.workspace(backends: [ControlledBackend(id: "other")])
        }
        let privateRoot = try await scheduler.workspace(backends: [child])
        let first = try await scheduler.submit(a, backendID: "controlled")
        await pause.waitForArrival()
        let second = try await privateRoot.submit(b, backendID: "controlled")
        #expect(await scheduler.snapshot().queuedRunIDs == [b.id])
        #expect(await child.observations().calls.isEmpty)
        await #expect(throws: InferenceFailure.self) { try await privateRoot.finish() }
        await pause.open()
        await expectCompleted(first)
        await expectCompleted(second)
        #expect(await child.observations().calls.contains(.executeStarted(b.id)))
        #expect(await !parent.observations().calls.contains(.executeStarted(b.id)))
        try await privateRoot.finish()
        let next = request()
        await #expect(throws: InferenceFailure.self) {
            _ = try await privateRoot.submit(next, backendID: "controlled")
        }
        let third = try await scheduler.submit(next, backendID: "controlled")
        await expectCompleted(third)
    }

    @Test func legacyRequestRoundTripsWithoutInventingExplicitPriority() throws {
        let old = request(), data = try JSONEncoder().encode(old)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["priority"] == nil)
        let restored = try JSONDecoder().decode(InferenceRequest.self, from: data)
        #expect(restored == old && restored.priority == nil)
        let low = background()
        #expect(try JSONDecoder().decode(InferenceRequest.self, from: JSONEncoder().encode(low)) == low)
    }
    @Test func interactiveQueuedWorkPrecedesBackgroundWithoutPreemptionOrEarlyRelease() async throws {
        let active = background(), low1 = background(), normal1 = request(), low2 = background(), normal2 = request()
        let gate = TestGate(), release = TestGate()
        let backend = ControlledBackend(plans: [active.id: TestPlan(executeGate: gate, releaseGate: release)])
        let engine = try runtime([backend]); let run = try await engine.submit(active, backendID: "controlled")
        await gate.waitForArrival()
        var runs: [InferenceRun] = []
        for input in [low1, normal1, low2, normal2] { runs.append(try await engine.submit(input, backendID: "controlled")) }
        #expect(await engine.snapshot().activeRunID == active.id)
        #expect(await engine.snapshot().queuedRunIDs == [normal1.id, normal2.id, low1.id, low2.id])
        await gate.open(); await release.waitForArrival()
        #expect(await backend.observations().calls.filter { if case .executeStarted = $0 { true } else { false } } == [.executeStarted(active.id)])
        await release.open(); await expectCompleted(run)
        for item in runs { await expectCompleted(item) }
        let observed = await backend.observations()
        #expect(observed.maximumConcurrentExecutions == 1)
        #expect(observed.calls.filter { if case .executeStarted = $0 { true } else { false } } == [active, normal1, normal2, low1, low2].map { .executeStarted($0.id) })
    }
    @Test func backgroundCancellationAndCapacityKeepExistingContract() async throws {
        let active = request(), low = background(), gate = TestGate()
        let backend = ControlledBackend(plans: [active.id: TestPlan(executeGate: gate)])
        let engine = try runtime([backend], queueCapacity: 1)
        let run = try await engine.submit(active, backendID: "controlled"); await gate.waitForArrival()
        let queued = try await engine.submit(low, backendID: "controlled")
        await expectSubmissionFailure(engine, request(), expected: .queueFull)
        await queued.cancel(); #expect(await queued.outcome() == .cancelled)
        let normal = try await engine.submit(request(), backendID: "controlled")
        await gate.open(); await expectCompleted(run); await expectCompleted(normal)
        #expect(!(await backend.observations().calls).contains(.estimate(low.id)))
    }
}
