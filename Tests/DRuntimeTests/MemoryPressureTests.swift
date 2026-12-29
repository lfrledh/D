import DInference
@testable import DRuntime
import Foundation
import Testing

private actor PressureProbe {
    var warnings: [@Sendable () async -> Void] = []
    var stopped = 0
    func observe(_ warning: @escaping @Sendable () async -> Void) -> (@Sendable () async -> Void) {
        warnings.append(warning)
        return { await self.didStop() }
    }
    private func didStop() { stopped += 1 }
    func warn(_ index: Int = 0) async { await warnings[index]() }
    var registrations: Int { warnings.count }
}

private actor PressureBackend: InferenceExecutionPlanning {
    nonisolated let descriptor = BackendDescriptor(id: "pressure", version: "1", capabilities: [.textGeneration])
    let estimateValue: ResourceEstimate
    var executeGate: TestGate?
    let releaseGate: TestGate?
    let failure: InferenceFailure?
    var requests: [InferenceRequest] = []
    var releases = 0
    init(peak: UInt64 = 90, margin: UInt64 = 20, executeGate: TestGate? = nil,
         releaseGate: TestGate? = nil, failure: InferenceFailure? = nil) {
        estimateValue = .init(peakBytes: peak, safetyMarginBytes: margin)
        self.executeGate = executeGate; self.releaseGate = releaseGate; self.failure = failure
    }
    func estimate(_ request: InferenceRequest) -> ResourceEstimate {
        request.explicitLowMemoryMethod == nil ? estimateValue : .init(peakBytes: 20)
    }
    func setExecuteGate(_ gate: TestGate) { executeGate = gate }
    func lowMemoryPlans(for request: InferenceRequest) throws -> [InferenceExecutionPlan] {
        [.init(request: try request.lowMemoryRequest(method: .layered), method: .layered,
               strategyVersion: 1, modelIdentityToken: "frozen")]
    }
    func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) throws {
        try plan.validateSemantics(original: original)
    }
    func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        try validate(plan, for: original)
        return try await execute(plan.request, emit: emit)
    }
    func execute(_ request: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        requests.append(request)
        try await emit(.textPartial(raw: "accepted", reasoning: "", text: "accepted"))
        await executeGate?.wait()
        if let failure { throw failure }
        try Task.checkCancellation()
        return .init()
    }
    func release() async { await releaseGate?.wait(); releases += 1 }
}

@Suite("Calibrated resident pressure stop", .timeLimit(.minutes(1)))
struct MemoryPressureTests {
    @Test func fitBoundariesAndLegacyDecoding() throws {
        let estimate = ResourceEstimate(peakBytes: 80, safetyMarginBytes: 20)
        #expect(estimate.fit(within: 100) == .comfortable)
        #expect(estimate.fit(within: 99) == .pressureMonitored)
        #expect(estimate.fit(within: 80) == .pressureMonitored)
        #expect(estimate.fit(within: 79) == .overBudget)
        #expect(ResourceEstimate(peakBytes: .max, safetyMarginBytes: 1).fit(within: .max) == .pressureMonitored)
        let legacy = Data(#"{"peakBytes":80,"confidence":"estimated"}"#.utf8)
        let decoded = try JSONDecoder().decode(ResourceEstimate.self, from: legacy)
        #expect(decoded.safetyMarginBytes == 0 && decoded.fit(within: 80) == .comfortable)
        #expect(try JSONDecoder().decode(ResourceEstimate.self, from: JSONEncoder().encode(estimate)) == estimate)
    }

    @Test func savedEstimatesPreserveMissingAndExplicitMargins() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for margin in [nil, UInt64(0), UInt64(1_073_741_824)] {
            var fields: [String: Any] = ["confidence": "estimated", "peakBytes": UInt64(12_504_421_920)]
            if let margin { fields["safetyMarginBytes"] = margin }
            let bytes = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
            let saved = try JSONDecoder().decode(ResourceEstimate.self, from: bytes)
            #expect(try encoder.encode(saved) == bytes)
            #expect(saved == ResourceEstimate(peakBytes: 12_504_421_920, safetyMarginBytes: margin ?? 0))
            #expect(saved.fit(within: 12_504_421_920) == ((margin ?? 0) == 0 ? .comfortable : .pressureMonitored))
        }
    }

    @Test(arguments: [0, 1, 2, 3]) func admissionUsesCoreForFallbackAndReserveForListener(_ route: Int) async throws {
        let backend = PressureBackend(peak: route == 2 ? 101 : 80, margin: route == 3 ? 0 : 20)
        let probe = PressureProbe()
        let budget: UInt64 = route == 1 ? 99 : 100
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: budget),
            decideLowMemory: { _ in
                #expect(route == 2)
                return .allowOnce
            }, observeMemoryPressure: { await probe.observe($0) })
        let original = InferenceRequest(model: .init(directory: URL(fileURLWithPath: "/fixture")),
            input: .text(.init(prompt: "unchanged", seed: 42)), loadingSelection: .automatic)
        let run = try await runtime.submit(original, backendID: "pressure")
        await expectCompleted(run)
        #expect(await probe.registrations == (route == 1 ? 1 : 0))
        #expect(await probe.stopped == (route == 1 ? 1 : 0))
        let expected: InferenceRequest
        if route == 2 { expected = try original.lowMemoryRequest(method: .layered) }
        else { expected = original }
        #expect(await backend.requests == [expected])
        await runtime.shutdown()
    }

    @Test func warningPreservesPrefixAndHoldsQueueUntilRelease() async throws {
        let execution = TestGate(), release = TestGate(), probe = PressureProbe()
        let backend = PressureBackend(executeGate: execution, releaseGate: release)
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let original = request()
        let run = try await runtime.submit(original, backendID: "pressure")
        await execution.waitForArrival()
        let next = try await runtime.submit(request(), backendID: "pressure")
        await probe.warn()
        await execution.open()
        await release.waitForArrival()
        #expect(await runtime.snapshot().phase == .releasing)
        #expect(await backend.requests.count == 1)
        #expect(await probe.stopped == 1)
        await probe.warn() // late callback during release is inert
        await release.open()
        #expect(await run.outcome() == .failed(.memoryPressureStopped))
        var prefix: [InferenceOutput] = []
        do { for try await event in run.events { prefix.append(event) }; Issue.record("Expected pressure terminal") }
        catch { #expect(error as? InferenceFailure == .memoryPressureStopped) }
        #expect(prefix == [.textPartial(raw: "accepted", reasoning: "", text: "accepted")])
        #expect(await run.executionRecord()?.reason == "pressureStopped")
        await expectCompleted(next)
        #expect(await backend.releases == 2)
        await runtime.shutdown()
    }

    @Test func ordinaryCancelAndReusedIDIgnoreOldWarnings() async throws {
        let gate = TestGate(), probe = PressureProbe(), backend = PressureBackend(executeGate: gate)
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let original = request()
        let first = try await runtime.submit(original, backendID: "pressure")
        await gate.waitForArrival()
        await first.cancel(); await probe.warn(); await gate.open()
        #expect(await first.outcome() == .cancelled)
        #expect(await first.executionRecord()?.reason == nil)
        let nextGate = TestGate()
        await backend.setExecuteGate(nextGate)
        let next = try await runtime.submit(original, backendID: "pressure")
        await nextGate.waitForArrival()
        await probe.warn()
        await first.cancel()
        await nextGate.open()
        await expectCompleted(next)
        await runtime.shutdown()
    }

    @Test func warningAtListenerRegistrationStopsBeforeLoading() async throws {
        let backend = PressureBackend()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { warning in await warning(); return {} })
        let run = try await runtime.submit(request(), backendID: "pressure")
        #expect(await run.outcome() == .failed(.memoryPressureStopped))
        #expect(await backend.requests.isEmpty)
        #expect(await backend.releases == 1)
        #expect(await run.executionRecord()?.executionStarted == false)
        await runtime.shutdown()
    }

    @Test(arguments: [InferenceFailure.inputIntegrityChanged("protected"), .resourceCleanupUnconfirmed("owned")])
    func pressureCannotHideProtectionFailures(_ failure: InferenceFailure) async throws {
        let gate = TestGate(), probe = PressureProbe()
        let backend = PressureBackend(executeGate: gate, failure: failure)
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let run = try await runtime.submit(request(), backendID: "pressure")
        await gate.waitForArrival(); await probe.warn(); await gate.open()
        #expect(await run.outcome() == .failed(failure))
        #expect(await run.executionRecord()?.reason != "pressureStopped")
        await runtime.shutdown()
    }

    /// macOS may never notify the process that holds the memory, so the level itself must count.
    @Test func aRisingSystemLevelWarnsWithoutANotification() async throws {
        let level = PressureLevel(), warned = PressureLevel()
        let stop = await RuntimeMemoryPressure.observation(level: { level.read() }, every: .milliseconds(5))({ warned.add() })
        let deadline = ContinuousClock.now + .seconds(1)
        while level.reads <= 2 && ContinuousClock.now < deadline {
            try await ContinuousClock().sleep(for: .milliseconds(5))
        }
        #expect(warned.value == 0 && level.reads > 2)
        level.set(2)
        for _ in 0..<200 where warned.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(warned.value == 1)
        await stop()
        let reads = level.reads
        try await Task.sleep(for: .milliseconds(60))
        #expect(level.reads == reads && warned.value == 1)
    }

    @Test func aStoppedObservationIgnoresLaterPressure() async throws {
        let level = PressureLevel(), warned = PressureLevel()
        let stop = await RuntimeMemoryPressure.observation(level: { level.read() }, every: .milliseconds(5))({ warned.add() })
        await stop()
        level.set(4)
        try await Task.sleep(for: .milliseconds(60))
        #expect(warned.value == 0)
    }

    #if os(macOS)
    @Test func theSystemLevelIsReadable() {
        #expect([1, 2, 4].contains(RuntimeMemoryPressure.systemLevel()))
    }
    #endif
}

private final class PressureLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int32 = 0, count = 0
    var value: Int32 { lock.withLock { current } }
    var reads: Int { lock.withLock { count } }
    func read() -> Int32 { lock.withLock { count += 1; return current } }
    func set(_ next: Int32) { lock.withLock { current = next } }
    func add() { lock.withLock { current += 1 } }
}
