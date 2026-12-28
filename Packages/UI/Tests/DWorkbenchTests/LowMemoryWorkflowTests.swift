import DTestSupport
import DInference
import DRuntime
import Foundation
import Testing
@testable import DWorkbench

private actor MemoryRecordBackend: InferenceExecutionPlanning {
    nonisolated let descriptor = BackendDescriptor(id: "memory.fixture", version: "1", capabilities: [.textGeneration])
    var calls = 0
    var requests: [InferenceRequest] = []
    var releases = 0
    var planned: [InferenceExecutionPlan] = []
    var executedPlans: [InferenceExecutionPlan] = []
    var sealFile: URL?
    func useSealFile(_ url: URL) { sealFile = url }
    private func modelSeal() throws -> String {
        guard let sealFile else { return "fixture-fixed-weights" }
        // Tiny CPU fixture only. Production planning uses ModelExecutionSeal.
        let attributes = try FileManager.default.attributesOfItem(atPath: sealFile.path)
        return "\(sealFile.path):\(attributes[.systemFileNumber]!):" + (try Data(contentsOf: sealFile).base64EncodedString())
    }
    var residentMargin: UInt64 = 0
    var residentWarning: (@Sendable () async -> Void)?
    func pressure(_ warning: @escaping @Sendable () async -> Void) { residentMargin = 20; residentWarning = warning }
    var action: (@Sendable () async throws -> Void)?
    func setAction(_ value: @escaping @Sendable () async throws -> Void) { action = value }
    func estimate(_ request: InferenceRequest) -> ResourceEstimate {
        .init(peakBytes: request.explicitLowMemoryMethod == nil ? 100 : 30,
              safetyMarginBytes: request.explicitLowMemoryMethod == nil ? residentMargin : 0)
    }
    func lowMemoryPlans(for request: InferenceRequest) throws -> [InferenceExecutionPlan] {
        let plan = InferenceExecutionPlan(request: try request.lowMemoryRequest(method: .layered), method: .layered,
            strategyVersion: 1, modelIdentityToken: try modelSeal())
        planned.append(plan)
        return [plan]
    }
    func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) throws {
        try plan.validateSemantics(original: original)
        guard try plan.modelIdentityToken == modelSeal() else {
            throw InferenceFailure.inputIntegrityChanged("Fixture model identity changed.")
        }
    }
    func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        try validate(plan, for: original)
        executedPlans.append(plan)
        return try await execute(plan.request, emit: emit)
    }
    func execute(_ request: InferenceRequest, emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        calls += 1; requests.append(request); try await action?()
        if request.explicitLowMemoryMethod == nil, let residentWarning {
            try await emit(.textPartial(raw: "preserved partial", reasoning: "", text: "preserved partial"))
            await residentWarning()
            try Task.checkCancellation()
        }
        try await emit(.textDelta("fixture output"))
        return .init(textResponse: .init(rawText: "fixture output", finalText: "fixture output", finishReason: .stop))
    }
    func release() { releases += 1 }
}

private actor WorkflowPressureProbe {
    var warning: (@Sendable () async -> Void)?
    func observe(_ warning: @escaping @Sendable () async -> Void) -> (@Sendable () async -> Void) {
        self.warning = warning
        return {}
    }
    func warn() async { await warning?() }
}

@Suite("Low-memory record through service, checkpoint and project reopen") @MainActor
struct LowMemoryWorkflowTests {
    @Test func rewriteRetainsBothDeniedAndAllowedDecisionRecords() async throws {
        for preference in [LowMemoryDecisionStore.Preference.deny, .allow] {
            let url = try root(), store = try await ProjectStore.create(at: url, name: "Rewrite decision")
            let settings = try #require(UserDefaults(suiteName: "D.Memory.Rewrite." + UUID().uuidString))
            let owner = LowMemoryDecisionStore(settings: settings); owner.setPreference(preference)
            let backend = MemoryRecordBackend()
            let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50), decideLowMemory: { try await owner.decide($0) })
            let service = service(store: store, runtime: runtime, operationID: "d.text.rewrite")
            var node = try #require(WorkflowRegistry.standard.operation("d.text.rewrite")).definition.makeNode()
            node.parameters["modelID"] = .text("text:fixture"); node.parameters["fallbackText"] = .text("original")
            let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: [:])
            try service.beginPlan()
            if preference == .deny {
                await #expect(throws: CancellationError.self) { _ = try await service.executeCall(context) }
            } else { _ = try await service.executeCall(context) }
            let records = service.executionRecords(for: context.stepID)
            #expect(records.count == 1)
            let record = try #require(records.first)
            #expect(record.decision == (preference == .deny ? .denyByPreference : .allowedByPreference))
            #expect(record.executionStarted == (preference == .allow))
            #expect(await backend.calls == (preference == .allow ? 1 : 0))
            try await store.close(); await runtime.shutdown()
        }
    }
    @Test func runtimeCancellationDismissesPendingAndNextRequestGetsItsOwnDecision() async throws {
        let settings = try #require(UserDefaults(suiteName: "D.B5.Queue." + UUID().uuidString))
        let owner = LowMemoryDecisionStore(settings: settings), backend = MemoryRecordBackend()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50), decideLowMemory: { try await owner.decide($0) })
        let request = InferenceRequest(model: .init(directory: URL(fileURLWithPath: "/fixture")), input: .text(.init(prompt: "fixture")), loadingSelection: .automatic)
        let first = try await runtime.submit(request, backendID: "memory.fixture")
        try await waitForTestState(.milliseconds(500), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pending != nil }
        let old = try #require(owner.pending)
        let second = try await runtime.submit(.init(model: request.model, input: request.input, loadingSelection: .automatic), backendID: "memory.fixture")
        await first.cancel()
        #expect(await first.outcome() == .cancelled)
        try await waitForTestState(.milliseconds(500), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pending != nil && owner.pending?.id != old.id }
        let next = try #require(owner.pending)
        #expect(next.id != old.id && owner.preference == .ask)
        #expect(!owner.resolve(proposalID: old.id, entryToken: old.entryToken, allow: true, remember: true))
        #expect(await backend.calls == 0)
        #expect(owner.resolve(proposalID: next.id, entryToken: next.entryToken, allow: true))
        guard case .completed = await second.outcome() else { Issue.record("Next authorized request did not run"); await runtime.shutdown(); return }
        #expect(await backend.calls == 1)
        #expect(owner.pending == nil && owner.preference == .ask)
        await runtime.shutdown()
    }
    private func node() throws -> WorkflowNode {
        var value = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)).definition.makeNode()
        value.parameters["modelID"] = .text("text:fixture")
        // Match the controlled engine used by this fixture, independently of catalog defaults.
        value.parameters["maximumOutputTokens"] = .integer(256)
        value.parameters["task"] = .text("Test")
        value.parameters["loadingStrategy"] = .text("automatic")
        return value
    }
    private func service(store: ProjectStore, runtime: InferenceRuntime, owner: LowMemoryDecisionStore? = nil,
                         operationID: String = WorkflowModelRoutes.qwen35) -> WorkflowServices {
        let session = WorkbenchSession(engine: runtime, backendID: "memory.fixture",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in }, lowMemoryDecisions: owner)
        return WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: store.rootURL, revision: "fixture"), backendID: "memory.fixture", operationID: operationID,
                textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                    profile: operationID == "d.text.rewrite" ? TextExecutionCapability.qwen2Profile : TextExecutionCapability.qwen35VLMProfile))
        }
    }
    private func root() throws -> URL {
        let directory = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        return URL(fileURLWithPath: directory).appendingPathComponent("B5-memory-" + UUID().uuidString + ".dproject")
    }

    @Test(arguments: [false, true]) func pressurePublishesBeforePromptAndRetryUsesExactRequest(_ retry: Bool) async throws {
        let url = try root(), store = try await ProjectStore.create(at: url, name: "Pressure retry")
        let preferences = try #require(UserDefaults(suiteName: "D.Pressure.Workflow." + UUID().uuidString))
        let owner = LowMemoryDecisionStore(settings: preferences)
        owner.setPreference(.allow)
        let backend = MemoryRecordBackend(), probe = WorkflowPressureProbe()
        await backend.pressure { await probe.warn() }
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let service = service(store: store, runtime: runtime, owner: owner)
        let context = WorkflowExecutionContext(node: try node(), stepID: UUID(), inputs: [:])
        try service.beginPlan()
        let task = Task { try await service.executeCall(context) }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pendingPressureRetry != nil }
        let proposal = try #require(owner.pendingPressureRetry)
        #expect(await backend.calls == 1)
        #expect(await backend.releases == 1)
        #expect(await runtime.snapshot().activeRunID == nil)
        let partials = try await store.workflowAssets(forStepID: context.stepID)
        let partial = try #require(partials.first)
        let content = try await store.workflowLanguageContent(partial)
        #expect(content.rawText == "preserved partial" && content.end?.cause == .pressureStopped)
        #expect(owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: retry))
        #expect(!owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: true))
        do {
            _ = try await task.value
            #expect(retry)
        } catch {
            #expect(!retry)
            #expect((error as? WorkflowOutputValidationFailure)?.end.cause == .pressureStopped)
        }
        let requests = await backend.requests
        #expect(requests.count == (retry ? 2 : 1))
        #expect(requests.first == proposal.request)
        if retry { #expect(requests.last == (try proposal.request.lowMemoryRequest(method: .layered))) }
        let records = service.executionRecords(for: context.stepID)
        #expect(records.count == (retry ? 2 : 1) && records.first?.reason == "pressureStopped")
        if retry { #expect(records.last?.submissionID != records.first?.submissionID) }
        #expect(try await store.workflowLanguageContent(partial) == content)
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowLanguageContent(partial) == content)
        try await reopened.close(); await runtime.shutdown()
    }

    @Test(arguments: ["unchanged", "sameLengthEdit", "sameLengthReplacement"])
    func pressureRetryRetainsModelSealAcrossDecision(_ mutation: String) async throws {
        let store = try await ProjectStore.create(at: root(), name: "Sealed pressure retry")
        let modelDirectory = store.rootURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: modelDirectory) }
        let file = modelDirectory.appendingPathComponent("weights.fixture")
        try Data("AAAA".utf8).write(to: file)
        let owner = LowMemoryDecisionStore(settings: try #require(UserDefaults(suiteName: "D.Pressure.Seal." + UUID().uuidString)))
        let backend = MemoryRecordBackend(), probe = WorkflowPressureProbe()
        await backend.useSealFile(file)
        await backend.pressure { await probe.warn() }
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let service = service(store: store, runtime: runtime, owner: owner)
        let context = WorkflowExecutionContext(node: try node(), stepID: UUID(), inputs: [:])
        try service.beginPlan()
        let task = Task { try await service.executeCall(context) }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pendingPressureRetry != nil }
        let proposal = try #require(owner.pendingPressureRetry)
        let plans = await backend.planned
        let sealed = try #require(plans.first)
        #expect(plans.count == 1 && proposal.record.modelIdentityToken == sealed.modelIdentityToken)
        #expect(await backend.calls == 1)
        #expect(await backend.releases == 1)
        let partial = try #require(try await store.workflowAssets(forStepID: context.stepID).first)
        let preserved = try await store.workflowLanguageContent(partial)
        if mutation == "sameLengthEdit" {
            try Data("BBBB".utf8).write(to: file)
        } else if mutation == "sameLengthReplacement" {
            try FileManager.default.moveItem(at: file, to: modelDirectory.appendingPathComponent("original.fixture"))
            try Data("AAAA".utf8).write(to: file)
        }
        #expect(try Data(contentsOf: file).count == 4)
        #expect(owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: true))
        #expect(!owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: true))
        do {
            _ = try await task.value
            #expect(mutation == "unchanged")
        } catch {
            #expect(mutation != "unchanged")
            #expect(error as? InferenceFailure == .inputIntegrityChanged("Fixture model identity changed."))
        }
        #expect(await backend.planned == plans) // No new baseline after pressure or consent.
        #expect(await backend.executedPlans == (mutation == "unchanged" ? [sealed] : []))
        #expect(await backend.calls == (mutation == "unchanged" ? 2 : 1))
        #expect(service.executionRecords(for: context.stepID).last?.executionStarted == (mutation == "unchanged"))
        #expect(try await store.workflowLanguageContent(partial) == preserved)
        try await store.close(); await runtime.shutdown()
    }

    @Test func declinedPressureStopsQuickAttemptsAfterPartialText() async throws {
        let store = try await ProjectStore.create(at: root(), name: "Pressure save recovery")
        let owner = LowMemoryDecisionStore(settings: try #require(UserDefaults(suiteName: "D.Pressure.Save." + UUID().uuidString)))
        let backend = MemoryRecordBackend(), probe = WorkflowPressureProbe()
        await backend.pressure { if await backend.calls == 1 { await probe.warn() } }
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let service = service(store: store, runtime: runtime, owner: owner)
        let quick = QuickGenerationController(store: store) { service }
        await quick.load()
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:fixture")
        let draft = try #require(quick.draft)
        quick.setParameter("maximumOutputTokens", value: .integer(256), draftID: draft.id)
        quick.setAttempts(3, draftID: draft.id)
        try #require(quick.draft?.attempts == 3 && quick.canStart)
        quick.start()
        try await waitForTestState(.milliseconds(3000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pendingPressureRetry != nil }
        let proposal = try #require(owner.pendingPressureRetry)
        #expect(owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: false))
        await quick.waitForCompletion()
        #expect(await backend.calls == 1)
        #expect(quick.state.runs.count == 1)
        #expect(quick.state.runs.first?.languageEnd?.cause == .pressureStopped)
        #expect(quick.presentedLanguageResult?.rawText == "preserved partial")
        await runtime.shutdown()
        try await store.close()
    }

    @Test func quickPressureSaveRecoveryNeverAutomaticallyRetriesInference() async throws {
        let store = try await ProjectStore.create(at: root(), name: "Pressure save recovery")
        let owner = LowMemoryDecisionStore(settings: try #require(UserDefaults(suiteName: "D.Pressure.Save." + UUID().uuidString)))
        let backend = MemoryRecordBackend(), probe = WorkflowPressureProbe()
        await backend.pressure { await probe.warn() }
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let service = service(store: store, runtime: runtime, owner: owner)
        let quick = QuickGenerationController(store: store) { service }
        await quick.load()
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:fixture")
        let draft = try #require(quick.draft)
        quick.setParameter("maximumOutputTokens", value: .integer(256), draftID: draft.id)
        #expect(quick.canStart)
        service.publicationCheckpoint = { stage in
            if case .assetDurable = stage { throw ProjectStoreError.io("controlled pressure publication failure") }
        }
        quick.start(); await quick.waitForCompletion()
        #expect(quick.pendingSaveRunID != nil && service.hasPendingSaves)
        #expect(owner.pendingPressureRetry == nil)
        #expect(await backend.calls == 1)
        service.publicationCheckpoint = nil
        await quick.retrySave()
        #expect(!service.hasPendingSaves && quick.pendingSaveRunID == nil)
        #expect(quick.state.runs.last?.languageEnd?.cause == .pressureStopped)
        #expect(owner.pendingPressureRetry == nil)
        #expect(await backend.calls == 1)
        try await quick.prepareForTermination(); try await store.close(); await runtime.shutdown()
    }

    @Test func pressureBeforeLoadCanBeDismissedWithoutDispatchOrLosingRequest() async throws {
        let store = try await ProjectStore.create(at: root(), name: "Loading pressure")
        let owner = LowMemoryDecisionStore(settings: try #require(UserDefaults(suiteName: "D.Pressure.Load." + UUID().uuidString)))
        let backend = MemoryRecordBackend()
        await backend.pressure {} // calibrated reserve; warning arrives before execute
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { warning in await warning(); return {} })
        let service = service(store: store, runtime: runtime, owner: owner)
        let context = WorkflowExecutionContext(node: try node(), stepID: UUID(), inputs: [:])
        try service.beginPlan()
        let task = Task { try await service.executeCall(context) }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pendingPressureRetry != nil }
        let proposal = try #require(owner.pendingPressureRetry)
        #expect(proposal.request.id == context.stepID && proposal.record.executionStarted == false)
        #expect(await backend.calls == 0)
        #expect(await backend.releases == 1)
        #expect(try await store.workflowAssets(forStepID: context.stepID).isEmpty)
        await service.cancel()
        do { _ = try await task.value; Issue.record("Cancelled decision ran") }
        catch { #expect(error is CancellationError) }
        #expect(!owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: true))
        #expect(await backend.calls == 0)
        try await store.close(); await runtime.shutdown()
    }

    @Test func chatExplicitPressureRetryKeepsPrefixAndBothSubmissionRecords() async throws {
        let store = try await ProjectStore.create(at: root(), name: "Chat pressure retry")
        let owner = LowMemoryDecisionStore(settings: try #require(UserDefaults(suiteName: "D.Pressure.Chat." + UUID().uuidString)))
        let backend = MemoryRecordBackend(), probe = WorkflowPressureProbe()
        await backend.pressure { await probe.warn() }
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100),
            observeMemoryPressure: { await probe.observe($0) })
        let service = service(store: store, runtime: runtime, owner: owner)
        let chat = ChatController(store: store) { service }
        await chat.load()
        let sessionID = try chat.newSession()
        try chat.updateConfiguration(node(), sessionID: sessionID)
        try chat.updateDraft("Keep exact question", sessionID: sessionID)
        try await chat.send(sessionID: sessionID)
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.pendingPressureRetry != nil }
        let proposal = try #require(owner.pendingPressureRetry)
        let attemptID = try #require(chat.selectedSession?.attempts.last?.id)
        let partial = try #require(try await store.workflowAssets(forStepID: attemptID).first)
        #expect(chat.selectedSession?.attempts.last?.rawText == "preserved partial")
        let firstPreview = chat.thoughtPreview
        let lateThought = service.languageThoughtPreviewChanged
        let latePhase = service.languageReasoningChanged
        let restart = service.languageRetryStarted
        service.languageRetryStarted = { [weak chat] step in
            restart(step)
            guard let chat else { Issue.record("Missing chat owner"); return }
            #expect(step == attemptID && chat.thoughtPreview !== firstPreview)
            lateThought(step, "old submission")
            latePhase(step, true)
            #expect(firstPreview.text.isEmpty && chat.thoughtPreview.text.isEmpty)
            #expect(chat.displayPhase == .preparing)
        }
        #expect(owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: true))
        await chat.waitForCompletion()
        #expect(chat.thoughtPreview !== firstPreview)
        let attempt = try #require(chat.selectedSession?.attempts.last)
        #expect(attempt.status == .completed && attempt.rawText == "fixture output")
        #expect(attempt.executionRecords?.count == 2)
        #expect(attempt.executionRecords?.first?.reason == "pressureStopped")
        #expect(try await store.workflowLanguageContent(partial).rawText == "preserved partial")
        let requests = await backend.requests
        let expectedRetry = try proposal.request.lowMemoryRequest(method: .layered)
        #expect(requests.count == 2 && requests.last == expectedRetry)
        try await chat.flush(); try await store.close(); await runtime.shutdown()
    }
    @Test func rejectedCallThenExplicitRetryKeepsBothDecisionsAcrossStoreReopen() async throws {
        let url = try root()
        var store = try await ProjectStore.create(at: url, name: "Memory fixture")
        let preferences = try #require(UserDefaults(suiteName: "D.B5.Workflow." + UUID().uuidString))
        let owner = LowMemoryDecisionStore(settings: preferences); owner.setPreference(.deny)
        let backend = MemoryRecordBackend()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50), decideLowMemory: { try await owner.decide($0) })
        var service = service(store: store, runtime: runtime)
        let graph = WorkflowGraph(nodes: [try node()])
        let plan = try WorkflowPlanCompiler().compile(graph, target: graph.nodes[0].id)
        let first = WorkflowPlanExecutor(executeCall: { try await service.executeCall($0) }, save: { _ in }, executionRecords: { service.executionRecords(for: $0) })
        try service.beginPlan()
        let denied = try await first.execute(.init(plan: plan))
        #expect(denied.state == .cancelled)
        #expect(await backend.calls == 0)
        let firstRecord = try #require(denied.records.first?.step.executionRecords?.first)
        #expect(firstRecord.decision == .denyByPreference && firstRecord.state == .stopped)
        var deniedRun = WorkflowRun(id: denied.runID, graph: graph, targetNodeID: graph.nodes[0].id, steps: denied.records.map(\.step), status: .cancelled)
        deniedRun.planCheckpoint = denied
        let deniedRevision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [deniedRun], expectedRevision: deniedRevision)
        try await store.close()
        store = try await ProjectStore.open(at: url)
        let recovered = try #require(try await store.workflowState().archive?.runs.first?.planCheckpoint)
        #expect(recovered == denied)
        service = self.service(store: store, runtime: runtime)
        // This controlled CPU test selects allow; it is not native human consent evidence.
        owner.setPreference(.allow)
        try service.beginPlan()
        let resumed = WorkflowPlanExecutor(executeCall: { try await service.executeCall($0) }, save: { _ in }, executionRecords: { service.executionRecords(for: $0) })
        let final = try await resumed.execute(WorkflowPlanExecutor.preparingRetry(recovered))
        #expect(final.state == .completed)
        #expect(await backend.calls == 1)
        let records = try #require(final.records.first?.step.executionRecords)
        #expect(records.count == 2 && records[0] == firstRecord && records[1].decision == .allowedByPreference)
        #expect(records[0].requestID == records[1].requestID && records[0].submissionID != records[1].submissionID)
        var run = WorkflowRun(id: final.runID, graph: graph, targetNodeID: graph.nodes[0].id, steps: final.records.map(\.step), status: .completed)
        run.planCheckpoint = final
        let revision = try #require(try await store.workflowState().archive?.revision)
        let saved = try await store.saveWorkflow(graphs: [graph], runs: [run], expectedRevision: revision)
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowState().archive == saved)
        #expect(try await reopened.workflowState().archive?.runs.first?.planCheckpoint?.records.first?.step.executionRecords == records)
        #expect(await backend.calls == 1)
        try await reopened.close(); await runtime.shutdown()
    }
    @Test func failedPublicationRetainsRecordAndSaveRetryDoesNotRunAgain() async throws {
        let url = try root(), store = try await ProjectStore.create(at: url, name: "Publication fixture")
        let moved = url.appendingPathExtension("temporarily-unavailable"), backend = MemoryRecordBackend()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 50), decideLowMemory: { _ in .allowOnce })
        let service = service(store: store, runtime: runtime), context = WorkflowExecutionContext(node: try node(), stepID: UUID(), inputs: [:])
        await backend.setAction { try FileManager.default.moveItem(at: url, to: moved) }
        try service.beginPlan()
        do { _ = try await service.executeCall(context); Issue.record("Expected publication failure") }
        catch { #expect(error is WorkflowSaveFailure) }
        let records = service.executionRecords(for: context.stepID)
        #expect(service.hasPendingSaves && records.count == 1 && records[0].decision == .allowOnce)
        try FileManager.default.moveItem(at: moved, to: url)
        try service.beginPlan(); _ = try await service.executeCall(context)
        #expect(!service.hasPendingSaves && service.executionRecords(for: context.stepID) == records)
        #expect(await backend.calls == 1)
        try await store.close(); await runtime.shutdown()
    }
}
