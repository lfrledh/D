import DTestSupport
import DInference
import DRuntime
import Foundation
import Testing
@testable import DWorkbench

private actor FastTextBackend: InferenceBackend {
    nonisolated let descriptor = BackendDescriptor(id: "fast-text", version: "fixture", capabilities: [.textGeneration])
    let deltas: [String]
    private(set) var released = false
    init(deltas: [String]) { self.deltas = deltas }
    func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate { .init(peakBytes: 1) }
    func execute(_ request: InferenceRequest, emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        for delta in deltas { try await emit(.textDelta(delta)) }
        let text = deltas.joined()
        return .init(textResponse: .init(rawText: text, finalText: text, finishReason: .stop))
    }
    func release() async { released = true }
}

private actor StagedTextBackend: InferenceBackend {
    nonisolated let descriptor = BackendDescriptor(id: "staged-text", version: "fixture", capabilities: [.textGeneration])
    private var observed: Set<String> = []
    private(set) var released = false
    func saw(_ value: String) { observed.insert(value) }
    func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate { .init(peakBytes: 1) }
    private func waitForDisplay(_ fragment: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !observed.contains(where: { $0.contains(fragment) }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func execute(_ request: InferenceRequest, emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        // No token or progress has been produced yet: stage polling must still run.
        try await waitForDisplay("Loading fixture")
        try await emit(.progress(completed: 1, total: 30))
        try await waitForDisplay("1/30")
        try await emit(.progress(completed: 2, total: 30))
        try await waitForDisplay("2/30")
        try await emit(.textDelta("完整回答"))
        return .init(textResponse: .init(rawText: "完整回答", finalText: "完整回答", finishReason: .stop))
    }
    func release() async { released = true }
}

@Suite("Authoritative stream collector", .timeLimit(.minutes(1)))
struct WorkflowEventCollectorTests {
    @Test @MainActor func actualServiceCoalescesDisplayWithoutLosingUnicode() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("Stream-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Stream.dproject"), name: "Stream")
        let deltas = (0..<2_048).map { "\($0):中e\u{301}👩🏽‍💻\n" }
        let backend = FastTextBackend(deltas: deltas)
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 1_024, eventBufferCapacity: 2))
        let session = WorkbenchSession(engine: runtime, backendID: "fast-text", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: { await runtime.shutdown() }, cleanup: {}, validateModel: { _ in }, textBackendID: "fast-text")
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root, revision: "fixture"),
                backendID: "fast-text", operationID: WorkflowModelRoutes.qwen35,
                textCapability: .init(maximumPromptTokens: 8_192, maximumOutputTokens: 4_096,
                    profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("fixture"); node.parameters["task"] = .text("Full answer")
        let step = UUID()
        var publications = 0, latest = "", lastNonempty = ""
        service.languagePreviewChanged = { owner, text in
            #expect(owner == step)
            latest = text; publications += 1
            if !text.isEmpty { lastNonempty = text }
            // Real MainActor callback deliberately takes time; collector has its own actor.
            Thread.sleep(forTimeInterval: 0.03)
        }
        try service.beginPlan()
        let result = try await service.executeCall(.init(node: node, stepID: step, inputs: [:]))
        guard case .outputs(let outputs) = result, let reference = outputs["raw"]?.asset else {
            Issue.record("Missing published answer"); return
        }
        #expect(lastNonempty == deltas.joined())
        #expect(latest == deltas.joined()) // Terminal owner takes over without a blank publication.
        #expect(try await store.workflowText(reference) == deltas.joined())
        #expect(publications < deltas.count / 4)
        #expect(await backend.released)
        let savedRecord = try #require(try await store.workflowState().archive?.assets.first { $0.reference == reference })
        #expect(savedRecord.metadata["application.stream.deltas"] == String(deltas.count))
        #expect(Double(savedRecord.metadata["application.stream.seconds"] ?? "") != nil)
        #expect(await runtime.snapshot().activeRunID == nil)
        print("S00 collector: deltas=\(deltas.count), display=\(publications), bytes=\(lastNonempty.utf8.count)")
        try await store.close()
    }

    @Test @MainActor func stageBeforeFirstDeltaAndNumericProgressBothReachTheActualService() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("Stages-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Stages.dproject"), name: "Stages")
        let backend = StagedTextBackend()
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 1_024))
        let session = WorkbenchSession(engine: runtime, backendID: "staged-text", status: {
            let current = await runtime.snapshot()
            return .init(activeRunID: current.activeRunID, phase: "Loading fixture", queuedRunIDs: [])
        }, shutdown: { await runtime.shutdown() }, cleanup: {}, validateModel: { _ in }, textBackendID: "staged-text")
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root, revision: "fixture"),
                backendID: "staged-text", operationID: WorkflowModelRoutes.qwen35,
                textCapability: .init(maximumPromptTokens: 8_192, maximumOutputTokens: 4_096,
                    profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var seen: [String] = []
        service.progress = { value in seen.append(value); Task { await backend.saw(value) } }
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("fixture"); node.parameters["task"] = .text("Answer")
        try service.beginPlan()
        _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:]))
        #expect(seen.contains("Loading fixture"))
        #expect(seen.contains { $0.contains("Loading fixture") } && seen.contains("1/30"))
        #expect(seen.contains("2/30"))
        #expect(await backend.released)
        #expect(await runtime.snapshot().activeRunID == nil)
        try await store.close()
    }


    @Test(arguments: [false, true])
    func splitResponseHasChannelBudgetEvenWithoutReasoning(thought: Bool) async {
        let chunk = String(repeating: "x", count: 524_289)
        for separate in [false, true] {
            let stream = AsyncThrowingStream<InferenceOutput, Error> { continuation in
                continuation.yield(.textPartial(raw: chunk, reasoning: thought ? chunk : "",
                                                text: thought ? "" : chunk))
                continuation.finish()
            }
            let collector = WorkflowEventCollector(separateChannels: separate)
            let run = InferenceRun(id: UUID(), events: stream, cancel: {}, outcome: { .cancelled })
            let error = await collector.consume(run)
            let result = await collector.snapshot()
            if separate {
                #expect(error == nil)
                #expect(result.partialResponse?.rawText == chunk)
                #expect(result.partialResponse?.reasoningText == (thought ? chunk : nil))
                #expect(result.partialResponse?.finalText == (thought ? nil : chunk))
            } else {
                #expect(error != nil)
                #expect(result.partialResponse == nil)
            }
        }
    }

    @Test func partialBudgetRejectsWholeEventWithoutMixingChannels() async throws {
        let stream = AsyncThrowingStream<InferenceOutput, Error> { continuation in
            continuation.yield(.textPartial(raw: "中", reasoning: "中", text: ""))
            continuation.yield(.textPartial(raw: "b", reasoning: "", text: "b"))
            continuation.finish()
        }
        let collector = WorkflowEventCollector(maximumBytes: 7)
        let run = InferenceRun(id: UUID(), events: stream, cancel: {}, outcome: { .cancelled })
        #expect(await collector.consume(run) != nil)
        let snapshot = await collector.snapshot()
        #expect(snapshot.text.isEmpty && snapshot.byteCount == 0)
        #expect(snapshot.reasoningRevision == 1 && snapshot.revision == 0)
        #expect(snapshot.partialResponse?.rawText == "中")
        #expect(snapshot.partialResponse?.reasoningText == "中")
        #expect(snapshot.partialResponse?.finalText == nil)
        #expect(snapshot.partialResponse?.finishReason == .incomplete)
        #expect(snapshot.partialResponse?.toolCalls.isEmpty == true)
    }

    @Test func budgetFailurePreservesAcceptedPrefix() async throws {
        let stream = AsyncThrowingStream<InferenceOutput, Error> { continuation in
            continuation.yield(.textDelta("abc")); continuation.yield(.textDelta("too much")); continuation.finish()
        }
        let collector = WorkflowEventCollector(maximumBytes: 3)
        let run = InferenceRun(id: UUID(), events: stream, cancel: {}, outcome: { .cancelled })
        #expect(await collector.consume(run) != nil)
        #expect(await collector.snapshot().text == "abc")
        #expect(await collector.snapshot().byteCount == 3)
    }
}

private actor StopPrefixBackend: InferenceBackend {
    nonisolated let descriptor = BackendDescriptor(id: "stop-prefix", version: "fixture", capabilities: [.textGeneration])
    var releaseEntered = false
    var mayRelease = false
    var sent = false
    let thoughtOnly: Bool
    private var observedThoughts = Set<String>()
    func didPreview(_ text: String) { observedThoughts.insert(text) }
    init(thoughtOnly: Bool = false) { self.thoughtOnly = thoughtOnly }
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    func permitRelease() {
        mayRelease = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
    func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate { .init(peakBytes: 1) }
    func execute(_ request: InferenceRequest, emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        let pieces = ["中", "e\u{301}", "👩🏽‍💻"]
        var prefix = ""
        for (index, value) in pieces.enumerated() {
            try await emit(thoughtOnly ? .textPartial(raw: value, reasoning: value, text: "") : .textDelta(value))
            // This case requires two distinct previews. Delivery can be coalesced when
            // MainActor is busy. Synchronize the fixture with actual UI observations
            // instead of guessing a refresh interval. The final piece is not gated:
            // cancellation must still drain the last accepted prefix without a preview.
            if thoughtOnly && index < pieces.count - 1 {
                prefix += value
                while !observedThoughts.contains(prefix) { try await Task.sleep(for: .milliseconds(5)) }
            }
        }
        sent = true
        while true { try await Task.sleep(for: .milliseconds(5)) }
    }
    func release() async {
        releaseEntered = true
        if !mayRelease { await withCheckedContinuation { releaseWaiter = $0 } }
    }
}
@MainActor extension WorkflowEventCollectorTests {
    @Test(arguments: [false, true]) func realRuntimeStopDrainsAcceptedPrefixBeforeTerminalAndRelease(thoughtOnly: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("StopPrefix-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "stop")
        let backend = StopPrefixBackend(thoughtOnly: thoughtOnly)
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 1024, eventBufferCapacity: 2))
        let session = WorkbenchSession(engine: runtime, backendID: "stop-prefix", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: { await runtime.shutdown() }, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root), backendID: "stop-prefix", operationID: WorkflowModelRoutes.qwen35,
                textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 4096, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("fixture")
        let id = UUID(); var terminal: WorkflowLanguageContent?
        var sizes = [Int]()
        service.languageThoughtPreviewChanged = { step, value in
            #expect(step == id)
            sizes.append(value.utf8.count)
            Task { await backend.didPreview(value) }
        }
        service.languageContentChanged = { step, value in #expect(step == id); terminal = value }
        try service.beginPlan()
        let operation = Task { try await service.executeCall(.init(node: node, stepID: id, inputs: [:])) }
        defer {
            if Task.isCancelled {
                operation.cancel()
                Task { await backend.permitRelease(); await service.cancel() }
            }
        }
        try await waitForTestState(polls: 400, onTimeout: { Issue.record($0) }) { await backend.sent }
        #expect(await backend.sent)
        if thoughtOnly {
            #expect(sizes.count >= 2 && sizes == sizes.sorted())
            #expect(service.streamedTextCharacterCount == 0)
        } else { #expect(sizes.isEmpty) }
        let stopping = Task { await service.cancel() }
        try await waitForTestState(polls: 400, onTimeout: { Issue.record($0) }) { await backend.releaseEntered }
        #expect(await backend.releaseEntered)
        #expect(terminal == nil)
        #expect(await runtime.snapshot().activeRunID != nil)
        await backend.permitRelease(); await stopping.value
        do { _ = try await operation.value; Issue.record("Stopped prefix cannot complete a Call") }
        catch let failure as WorkflowOutputValidationFailure { #expect(failure.stopped) }
        #expect(terminal?.end?.cause == .stopped && terminal?.rawText == "中e\u{301}👩🏽‍💻")
        if thoughtOnly {
            #expect(terminal?.response?.reasoningText == "中e\u{301}👩🏽‍💻")
            #expect(terminal?.response?.finalText == nil)
        }
        let reference = try #require(try await store.workflowAssets(forStepID: id).first)
        #expect(try await store.workflowText(reference) == terminal?.rawText)
        #expect(await runtime.snapshot().activeRunID == nil)
        await runtime.shutdown(); try await store.close()
    }
}
