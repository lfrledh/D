import DAdapterTextEngine
import DInference
import DMLXBackend
import DRuntime
import Foundation
import Testing
@testable import DWorkbench

/// Opt in on an isolated copy. Never read a model path from a project or the user's default library.
@Suite(.serialized) @MainActor
struct NodeIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_NODE_TEST_CATALOG_ID"] != nil))
    func offeredSinglePromptNode() async throws {
        let env = ProcessInfo.processInfo.environment
        let catalogID = try #require(env["D_NODE_TEST_CATALOG_ID"])
        let entry = try #require(ModelCatalog.entries().first { $0.id == catalogID })
        let identity = try #require(entry.workflowIdentity)
        let operation = try #require(entry.workflowProfileID)
        try #require(WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: identity))
        try #require(operation == "d.model.language" && !WorkflowModelRoutes.acceptsOrderedMessages(operation))
        let source = URL(fileURLWithPath: try #require(env["D_TEST_TEXT_MODEL"]))
        let root = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("real-node-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let project = root.appendingPathComponent("Q.dproject")
        let store = try await ProjectStore.create(at: project, name: "Node acceptance")
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("Library"))
        let backend = try MLXTextBackend(configuration: .init(maximumPromptTokens: 32768, maximumOutputTokens: 8192))
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 12 * 1024 * 1024 * 1024))
        let session = WorkbenchSession(engine: ModelLibraryInferenceEngine(base: runtime, library: library),
            backendID: backend.descriptor.id, status: {
                let status = await runtime.snapshot()
                return .init(activeRunID: status.activeRunID, phase: status.phase?.rawValue, queuedRunIDs: status.queuedRunIDs)
            }, shutdown: { await runtime.shutdown() }, cleanup: {}, validateModel: { _ in },
            textBackendID: backend.descriptor.id, textCapability: backend.executionCapability)
        do {
            let key = try await library.registerExisting(at: source, catalogID: catalogID)
            let ref = try await library.resolve(key)
            try #require(ref.revision == entry.revision)
            print("NODE-VERIFIED", catalogID, identity, root.lastPathComponent)
            func services() -> WorkflowServices {
                WorkflowServices(store: store, session: session, resolveModel: { kind, selected in
                    guard kind == .text, selected == identity else { throw DIssue("wrong identity") }
                    return .init(identity: identity, reference: try await library.resolve(key),
                        backendID: backend.descriptor.id, textCapability: backend.executionCapability)
                })
            }
            let quick = QuickGenerationController(store: store, makeServices: services)
            await quick.load()
            quick.select(operationID: operation, modelID: identity)
            let draft = try #require(quick.draft?.id)
            func set(_ name: String, _ value: WorkflowScalar) { quick.setParameter(name, value: value, draftID: draft) }
            set("maximumPromptTokens", .integer(2048))
            set("maximumOutputTokens", .integer(96))
            set("temperature", .decimal(0))
            set("task", .text("Describe a red boat in one short sentence."))
            try #require(quick.canStart)
            quick.start()
            await quick.waitForCompletion()
            let first = try #require(quick.state.runs.last)
            try #require(first.status == .completed, Comment(rawValue: first.issue ?? quick.error ?? "incomplete"))
            let response = try #require(first.outputs["output"]?.datum?.text)
            try #require(!response.isEmpty)
            print("NODE-RESULT", response.prefix(200))
            let raw = try #require(first.outputs["raw"]?.asset)
            set("maximumOutputTokens", .integer(768))
            set("task", .text("Write a detailed 600 word travel guide to Tokyo."))
            try #require(quick.canStart)
            quick.start()
            let deadline = ContinuousClock.now.advanced(by: .seconds(90))
            while quick.isRunning && quick.visibleStreamingText.isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let sawText = !quick.visibleStreamingText.isEmpty && quick.isRunning
            await quick.cancel()
            await quick.waitForCompletion()
            try #require(sawText)
            try #require(quick.state.runs.last?.status == .cancelled)
            let idle = await runtime.snapshot()
            try #require(idle.activeRunID == nil && idle.reservedBytes == 0 && idle.queuedRunIDs.isEmpty)
            let records = await library.snapshot().records
            try #require(records.first(where: { $0.id == key })?.activeLeaseCount == 0)
            print("NODE-CANCEL drained")
            let canvas = WorkflowController(services: services())
            await canvas.load()
            canvas.addExample("text")
            let node = try #require(canvas.graph?.nodes.first { $0.operationID == "d.text.rewrite" }?.id)
            canvas.setParameter(nodeID: node, key: "modelID", value: .text(identity))
            canvas.setParameter(nodeID: node, key: "maximumOutputTokens", value: .integer(96))
            await canvas.run(target: node, only: false)
            let run = try #require(canvas.runs.last)
            try #require(run.status == .completed)
            let asset = try #require(run.steps.first { $0.node.id == node }?.outputs["output"]?.asset)
            let bytes = try await store.workflowData(asset)
            try #require(!bytes.isEmpty)
            let receipt = try await store.exportWorkflowAssets([raw, asset], name: "R2", exportID: UUID(), directory: root)
            try await quick.prepareForTermination()
            try await canvas.close()
            try await store.close()
            await runtime.shutdown()
            try await library.shutdown()
            let again = try await ProjectStore.open(at: project)
            let old = try await again.workflowState().archive
            #expect(old?.runs.contains(where: { $0.id == run.id }) == true)
            #expect(try await again.quickCreationState().runs.contains { $0.id == first.id })
            #expect(try await again.workflowData(asset) == bytes)
            let verified = try await again.exportWorkflowAssets([raw, asset], name: "R2", exportID: receipt.id, directory: root, verifyOnly: true)
            #expect(verified == receipt)
            try await again.close()
            print("NODE-REOPEN", bytes.count, receipt.hashes)
        } catch {
            await runtime.shutdown()
            try? await store.close()
            try? await library.shutdown()
            throw error
        }
    }
}
