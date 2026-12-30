import DInference
import DRuntime
import Foundation
import Testing

private actor PlanningBackend: InferenceExecutionPlanning {
    nonisolated let descriptor = BackendDescriptor(id: "planning", version: "1", capabilities: [.textGeneration])
    var seal = "weight-version-1"
    var executed: [InferenceRequest] = []
    var released = 0
    var plans = 0
    var executionFailure: InferenceFailure?
    func failExecution(_ failure: InferenceFailure) { executionFailure = failure }
    var preferred: UInt64 = 100
    var lower: UInt64 = 30
    func changeSeal() { seal = "weight-version-2" }
    func estimate(_ request: InferenceRequest) -> ResourceEstimate {
        .init(peakBytes: request.explicitLowMemoryMethod == nil ? preferred : lower)
    }
    func lowMemoryPlans(for request: InferenceRequest) throws -> [InferenceExecutionPlan] {
        plans += 1
        return [.init(request: try request.lowMemoryRequest(method: .layered), method: .layered,
                      strategyVersion: 1, modelIdentityToken: seal)]
    }
    func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) throws {
        try plan.validateSemantics(original: original)
        guard plan.modelIdentityToken == seal else { throw InferenceFailure.inputIntegrityChanged("Changed checkpoint") }
    }
    func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        try validate(plan, for: original)
        return try await execute(plan.request, emit: emit)
    }
    func execute(_ request: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        executed.append(request)
        if let executionFailure { throw executionFailure }
        return .init(metadata: ["sameWeights": seal])
    }
    func release() { released += 1 }
    func counts() -> (Int, Int, Int) { (plans, executed.count, released) }
}

@Suite("Explicit low-memory permission", .timeLimit(.minutes(1)))
struct LowMemoryConsentTests {
    @Test func streamingOnlyChangesTheLoadingFieldOnVideoSnapshots() throws {
        let model = ModelReference(directory: URL(fileURLWithPath: "/exact-video"), revision: "r1", installationID: UUID())
        func frame(_ n: String) -> VideoFrameReference {
            .init(url: URL(fileURLWithPath: "/frames/\(n).png"), width: 832, height: 480,
                  byteCount: 12345, contentSHA256: String(repeating: n, count: 64))
        }
        let unknown = ExecutionProfileReference(identifier: "probe.video.unrecognized", revision: 4)
        func input(_ options: VideoAdapterOptions?, _ profile: ExecutionProfileReference) -> InferenceInput {
            .video(.init(prompt: "same", negativePrompt: "negative", width: 832, height: 480, frameCount: 17,
                frameRate: .init(numerator: 24000, denominator: 1001), steps: 50, guidanceScale: 4,
                scheduleShift: 5, seed: .max, executionProfile: profile, adapterOptions: options,
                firstFrame: frame("1"), lastFrame: frame("2")))
        }
        let stg = Float(bitPattern: 0x3f80_0001)
        let pairs: [(VideoAdapterOptions, VideoAdapterOptions)] = [
            (.wan(streamWeights: false), .wan(streamWeights: true)),
            (.h3(streamWeights: false), .h3(streamWeights: true)),
            (.ltx(streamWeights: false, spatiotemporalGuidance: stg),
             .ltx(streamWeights: true, spatiotemporalGuidance: stg))
        ]
        for (base, expected) in pairs {
            let resident = try InferenceRequest.freeze(model: model, input: input(base, unknown),
                memoryBudgetBytes: 123456, priority: .background, loadingSelection: .automatic)
            let streaming = try resident.lowMemoryRequest(method: .streaming)
            let matched = try InferenceRequest.freeze(id: resident.id, model: model, input: input(expected, unknown),
                memoryBudgetBytes: 123456, priority: .background)
            #expect(streaming == matched)
            #expect(try streaming.lowMemoryRequest(method: .streaming) == streaming)
            #expect(streaming.explicitLowMemoryMethod == .streaming)
            #expect(resident.explicitLowMemoryMethod == nil)
            #expect(throws: InferenceFailure.self) {
                try InferenceRequest.freeze(model: model, input: streaming.input, loadingSelection: .automatic)
            }
            #expect(try JSONDecoder().decode(InferenceRequest.self, from: JSONEncoder().encode(streaming)) == streaming)
        }
        // An unknown historical profile with no adapter remains readable but
        // cannot acquire the default legacy streaming strategy.
        let old = try InferenceRequest.freeze(model: model, input: input(nil, unknown))
        #expect(old.explicitLowMemoryMethod == nil)
        #expect(throws: InferenceFailure.self) { try old.lowMemoryRequest(method: .streaming) }
    }

    @Test func wanAndSA3PlansPreserveEverySemanticFieldAndRoundTrip() throws {
        let model = ModelReference(directory: URL(fileURLWithPath: "/exact-original"), revision: "fixed")
        let audio = AudioRequest(operation: .generate, prompt: "unchanged", durationSeconds: 8,
            seed: 42, steps: 8, guidanceScale: 3)
        let video = VideoRequest(prompt: "unchanged", negativePrompt: "negative", width: 512, height: 320,
            frameCount: 25, frameRate: .init(numerator: 24), steps: 30, guidanceScale: 3,
            scheduleShift: 8, seed: 42, executionProfile: VideoExecutionCapability.wan21.profile)
        for (input, method): (InferenceInput, LowMemoryMethod) in [(.audio(audio), .layered), (.video(video), .streaming)] {
            let original = InferenceRequest(model: model, input: input, loadingSelection: .automatic)
            let selected = try original.lowMemoryRequest(method: method)
            let plan = InferenceExecutionPlan(request: selected, method: method, strategyVersion: 1, modelIdentityToken: "sealed")
            try plan.validateSemantics(original: original)
            #expect(selected.explicitLowMemoryMethod == method)
            let log = InferenceExecutionRecord(request: selected,
                backend: .init(id: "legacy", version: "1", capabilities: []), budget: 136)
            #expect(log.preferredMode == (method == .layered ? "ssdLayered" : "streaming"))
            #expect(selected.loadingSelection == nil && original.loadingSelection == .automatic)
            #expect(selected.id == original.id && selected.model == original.model)
            #expect(log.method == method && log.explicitlySelected)
            #expect(try JSONDecoder().decode(InferenceRequest.self, from: JSONEncoder().encode(selected)) == selected)
            #expect(original.explicitLowMemoryMethod == nil)
        }
        let legacy = try JSONEncoder().encode(audio)
        #expect(!String(decoding: legacy, as: UTF8.self).contains("loadingStrategy"))
        #expect(try JSONDecoder().decode(AudioRequest.self, from: legacy).diffusion?.loadingStrategy == nil)
    }

    private func request(automatic: Bool = true, layered: Bool = false, id: UUID = UUID()) -> InferenceRequest {
        .init(id: id, model: .init(directory: URL(fileURLWithPath: "/exact-q4"), revision: "checkpoint"),
              input: .text(.init(prompt: "unchanged input", loadingStrategy: layered ? .ssdLayered : .resident)),
              loadingSelection: automatic ? .automatic : nil)
    }
    private func engine(_ backend: PlanningBackend,
                        decision: (@Sendable (LowMemoryProposal) async throws -> LowMemoryDecision)? = nil) throws -> InferenceRuntime {
        try .init(backends: [backend], configuration: .init(memoryBudgetBytes: 50), decideLowMemory: decision)
    }
    @Test(arguments: [true, false]) func ownerConflictPrecedesComputation(busy: Bool) async throws {
        let backend = PlanningBackend()
        let failure: InferenceFailure = busy ? .executionBusy(preparingModel: true) : .backendFailed("after start")
        await backend.failExecution(failure)
        let runtime = try engine(backend) { _ in .allowOnce }
        let run = try await runtime.submit(request(), backendID: "planning")
        #expect(await run.outcome() == .failed(failure))
        let record = try #require(await run.executionRecord())
        #expect(record.executionStarted == !busy)
        #expect(record.decision == .allowOnce && record.state == .failed)
        #expect(await backend.counts() == (1, 1, 1))
        await runtime.shutdown()
    }

    @Test func noInteractiveOwnerNeverAssumesConsent() async throws {
        let backend = PlanningBackend()
        let actual = try engine(backend)
        let run = try await actual.submit(request(), backendID: "planning")
        #expect(await run.outcome() == .failed(.lowMemoryDecisionRequired))
        #expect(await backend.counts() == (1, 0, 1))
        #expect(await run.executionRecord()?.state == .failed)
        #expect(await run.executionRecord()?.decision == nil)
        await actual.shutdown()
    }
    @Test func waitingReservesNoWeightsAndApprovalChangesOnlyResidency() async throws {
        let backend = PlanningBackend(), gate = TestGate()
        let original = request()
        let runtime = try engine(backend) { proposal in
            #expect(proposal.original == original)
            #expect(proposal.plan.request.model == original.model)
            await gate.wait(); return .allowOnce
        }
        let run = try await runtime.submit(original, backendID: "planning")
        await gate.waitForArrival()
        let snapshot = await runtime.snapshot()
        #expect(snapshot.phase == .awaitingLowMemoryDecision && snapshot.reservedBytes == 0)
        #expect(await backend.counts() == (1, 0, 0))
        #expect(await run.executionRecord()?.state == .awaitingDecision)
        await gate.open()
        await expectCompleted(run)
        #expect(await backend.executed == [try original.lowMemoryRequest(method: .layered)])
        let record = try #require(await run.executionRecord())
        #expect(record.decision == .allowOnce && record.state == .completed && record.requestID == original.id)
        #expect(record.candidates.count == 1 && record.candidates[0].withinBudget)
        #expect(try JSONDecoder().decode(InferenceExecutionRecord.self, from: JSONEncoder().encode(record)) == record)
        await runtime.shutdown()
    }
    @Test(arguments: [LowMemoryDecision.userStopped, .denyByPreference])
    func refusalIsStoppedNotModelFailure(_ decision: LowMemoryDecision) async throws {
        let backend = PlanningBackend()
        let actual = try engine(backend) { _ in decision }
        let run = try await actual.submit(request(), backendID: "planning")
        #expect(await run.outcome() == .cancelled)
        #expect(await backend.counts() == (1, 0, 1))
        #expect(await run.executionRecord()?.state == .stopped)
        #expect(await run.executionRecord()?.decision == decision)
        await actual.shutdown()
    }
    @Test func changedApprovedFilesCannotLoad() async throws {
        let backend = PlanningBackend()
        let runtime = try engine(backend) { _ in await backend.changeSeal(); return .allowOnce }
        let run = try await runtime.submit(request(), backendID: "planning")
        #expect(await run.outcome() == .failed(.inputIntegrityChanged("Changed checkpoint")))
        #expect(await backend.counts() == (1, 0, 1))
        await runtime.shutdown()
    }
    @Test func fixedChoicesKeepMeaningAndFastBudgetNeverAsks() async throws {
        let backend = PlanningBackend()
        let runtime = try engine(backend) { _ in Issue.record("Fixed strategy asked"); return .allowedByPreference }
        let fixed = try await runtime.submit(request(automatic: false), backendID: "planning")
        #expect(await fixed.outcome() == .failed(.memoryBudgetExceeded(required: 100, limit: 50)))
        let explicit = try await runtime.submit(request(automatic: false, layered: true), backendID: "planning")
        await expectCompleted(explicit)
        #expect(await explicit.executionRecord()?.explicitlySelected == true)
        #expect(await explicit.executionRecord()?.decision == nil)
        #expect(await backend.counts() == (0, 1, 2))
        await runtime.shutdown()
        let fast = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            decideLowMemory: { _ in Issue.record("Within budget asked"); return .userStopped })
        await expectCompleted(try await fast.submit(request(), backendID: "planning"))
        #expect(await backend.counts() == (0, 2, 3))
        await fast.shutdown()
    }
    @Test func lateApprovalAfterCancellationNeverExecutesOrCancelsReusedID() async throws {
        let backend = PlanningBackend(), gate = TestGate(), id = UUID()
        let runtime = try engine(backend) { _ in await gate.wait(); return .allowOnce }
        let old = try await runtime.submit(request(id: id), backendID: "planning")
        await gate.waitForArrival()
        await old.cancel(); await gate.open()
        #expect(await old.outcome() == .cancelled)
        #expect(await backend.executed.isEmpty)
        let next = try await runtime.submit(request(id: id), backendID: "planning")
        await old.cancel()
        await expectCompleted(next)
        #expect(await backend.executed.count == 1)
        await runtime.shutdown()
    }
    @Test func plannerCannotModifyPromptModelOrSeed() throws {
        let original = request()
        for input in [TextRequest(prompt: "modified prompt", loadingStrategy: .ssdLayered),
                      TextRequest(prompt: "unchanged input", seed: 42, loadingStrategy: .ssdLayered)] {
            let changed = InferenceRequest(id: original.id, model: original.model, input: .text(input))
            #expect(throws: InferenceFailure.self) {
                try InferenceExecutionPlan(request: changed, method: .layered, strategyVersion: 1,
                    modelIdentityToken: "same").validateSemantics(original: original)
            }
        }
        let changedModel = InferenceRequest(id: original.id, model: .init(directory: URL(fileURLWithPath: "/smaller")),
            input: try original.lowMemoryRequest(method: .layered).input)
        #expect(throws: InferenceFailure.self) {
            try InferenceExecutionPlan(request: changedModel, method: .layered, strategyVersion: 1,
                modelIdentityToken: "same").validateSemantics(original: original)
        }
    }
}

private actor PreparedLeaseProbe {
    var returned = 0
    var released = 0
    var tokens: [UUID] = []
    func capture(_ token: UUID) { returned += 1; tokens.append(token) }
    func release() { released += 1 }
}

extension LowMemoryConsentTests {
    @Test func preparedCopyKeepsFrozenRequestAndRecordsExactExecutionModel() async throws {
        let backend = PlanningBackend(), probe = PreparedLeaseProbe(), original = request()
        let copy = ModelReference(directory: URL(fileURLWithPath: "/managed/exact-q4"), revision: original.model.revision)
        let expectedEffective = try original.lowMemoryRequest(method: .layered)
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50),
            decideLowMemory: { _ in .allowedByPreference }, prepareModelFiles: { effective, token in
                #expect(effective == expectedEffective)
                await probe.capture(token)
                return .init(reference: copy, preparationIdentity: "verified-exact-copy-v1", release: {
                    #expect(await backend.released == 1)
                    await probe.release()
                })
            })
        let run = try await runtime.submit(original, backendID: "planning")
        await expectCompleted(run)
        let record = try #require(await run.executionRecord())
        #expect(record.model == original.model && record.executionModel == copy && record.executionStarted == true)
        #expect(record.preparationIdentity == "verified-exact-copy-v1")
        #expect(await probe.tokens == [record.submissionID])
        #expect(await probe.released == 1)
        let executed = try #require(await backend.executed.first)
        #expect(executed.model == copy && executed.id == original.id)
        #expect(executed.input == (try original.lowMemoryRequest(method: .layered).input))
        #expect(try JSONDecoder().decode(InferenceExecutionRecord.self, from: JSONEncoder().encode(record)) == record)
        await runtime.shutdown()
    }
    @Test func cancellationAtPreparedLeaseReturnDrainsWithoutExecuting() async throws {
        let backend = PlanningBackend(), probe = PreparedLeaseProbe(), gate = TestGate()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50),
            prepareModelFiles: { request, token in
                await probe.capture(token); await gate.wait()
                return .init(reference: request.model, preparationIdentity: "prepared", release: { await probe.release() })
            })
        let run = try await runtime.submit(request(automatic: false, layered: true), backendID: "planning")
        await gate.waitForArrival(); await run.cancel(); await gate.open()
        #expect(await run.outcome() == .cancelled)
        #expect(await backend.executed.isEmpty)
        #expect(await probe.released == 1)
        #expect(await run.executionRecord()?.executionStarted == false)
        await runtime.shutdown()
    }
    @Test(arguments: [false, true]) func preparedLeaseHonorsChangedSourceAndUnconfirmedCleanup(uncertain: Bool) async throws {
        let backend = PlanningBackend(), probe = PreparedLeaseProbe()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50),
            decideLowMemory: { _ in .allowOnce }, prepareModelFiles: { request, token in
                await probe.capture(token)
                if uncertain { await backend.failExecution(.resourceCleanupUnconfirmed("owned child still active")) }
                else { await backend.changeSeal() }
                return .init(reference: request.model, preparationIdentity: "prepared", release: { await probe.release() })
            })
        let run = try await runtime.submit(request(), backendID: "planning")
        let expected: RunOutcome = uncertain ? .failed(.resourceCleanupUnconfirmed("owned child still active")) : .failed(.inputIntegrityChanged("Changed checkpoint"))
        #expect(await run.outcome() == expected)
        #expect(await probe.released == (uncertain ? 0 : 1))
        #expect(await backend.executed.count == (uncertain ? 1 : 0))
        await runtime.shutdown()
    }
}
