import DTestSupport
import CryptoKit
import DInference
import Darwin
import Foundation
import ImageIO
import CoreGraphics
import Testing
import Observation
import Synchronization
import UniformTypeIdentifiers
@testable import DWorkbench

actor WorkflowSubmitGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var opened = false
    private(set) var entered = false
    func wait() async { entered = true; if opened { return }; await withCheckedContinuation { waiting = $0 } }
    func open() { opened = true; waiting?.resume(); waiting = nil }
}
@MainActor final class WorkflowSaveSwitch { var fails = true }

extension WorkflowLifecycleTests {
    func checkImageSupply(operation: String, modelRevision: String, offered: Bool) async throws {
        let (_, store, engine, controller) = try await fixture()
        let session = WorkbenchSession(engine: engine, backendID: "image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        var resolutions = 0
        let services = WorkflowServices(store: store, session: session) { _, _ in
            resolutions += 1
            throw DIssue("Offline fixture", code: "state.failure.installedModelRequiredForNode")
        }
        var node = try #require(WorkflowRegistry.standard.operation(operation)).definition.makeNode()
        let id = "image:" + modelRevision
        node.parameters["modelID"] = .text(id)
        node.parameters["promptText"] = .text("A red cup")
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [WorkflowGraph(nodes: [node])], runs: [], expectedRevision: revision)
        await controller.load()
        #expect(controller.selectedNode == node)
        var quick = QuickCreationState()
        let draft = QuickDraft(id: node.operationID + "|" + id, node: node)
        quick.drafts = [draft]
        quick.selectedDraftID = draft.id
        let loaded = try JSONDecoder().decode(QuickCreationState.self, from: quick.checkedPublication())
        try loaded.validate()
        #expect(loaded == quick)
        let expected = offered ? "state.failure.installedModelRequiredForNode" : "model.availability.notInThisVersion"
        #expect(QuickGenerationController.validationIssue(draft)?.code == (offered ? nil : expected))
        let selection = try #require(controller.modelSelection(for: node))
        #expect(selection.identity == id && selection.source == .manual)
        #expect(selection.blockerCode == (offered ? nil : expected))
        do {
            try await services.checkPlannedModel(node, kind: .image, hasReference: false)
            Issue.record("Missing installation accepted during preflight")
        } catch let issue as DIssue { #expect(issue.code == expected) }
        do {
            _ = try await services.prepare(WorkflowGraph(nodes: [node]), nodes: [node.id])
            Issue.record("Missing installation accepted during preparation")
        } catch let issue as DIssue { #expect(issue.code == expected) }
        #expect(resolutions == (offered ? 2 : 0))
        #expect(await engine.requests.isEmpty)
        controller.copySelected()
        #expect(controller.graph?.nodes.count == (offered ? 2 : 1))
        controller.addNode(operationID: node.operationID, modelID: id)
        #expect(controller.graph?.nodes.count == (offered ? 3 : 1))
        #expect(controller.graph?.nodes.first == node)
        try await controller.close()
        try await store.close()
    }

}

actor WorkflowFixtureEngine: InferenceEngine {
    let directory: URL
    var requests: [InferenceRequest] = []
    var textStop = "stop"
    func truncateText() { textStop = "length" }
    var failSecondImage = false
    var recordsEnabled = false
    func enableExecutionRecords() { recordsEnabled = true }
    var gate: WorkflowSubmitGate?
    var submitAction: (@MainActor @Sendable () async throws -> Void)?
    var terminalFailure: InferenceFailure?
    func configure(action: (@MainActor @Sendable () async throws -> Void)? = nil, failure: InferenceFailure? = nil) {
        submitAction = action; terminalFailure = failure
    }
    init(directory: URL) { self.directory = directory }
    func failSecond() { failSecondImage = true }
    func suspend(using gate: WorkflowSubmitGate) { self.gate = gate }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        requests.append(request)
        try await submitAction?()
        if let terminalFailure {
            return InferenceRun(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {}, outcome: { .failed(terminalFailure) })
        }
        if let gate { await gate.wait() }
        let result: InferenceResult
        let outputs: [InferenceOutput]
        switch request.input {
        case .text:
            outputs = [.textDelta("清晨的花园 👩🏽‍🎨 e\u{301}")]; result = .init(metadata: ["fixture":"CPU", "stopReason":textStop])
        case .image, .declared:
            let input = try #require(try request.input.frozenImage())
            let images = requests.filter { $0.input.capability == .imageGeneration }
            if failSecondImage && images.count == 2 { throw DIssue("controlled candidate failure") }
            let folder = directory.appendingPathComponent(request.id.uuidString + "-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("image.png")
            try workflowFixturePNG(width: input.width, height: input.height).write(to: url)
            let artifact = ArtifactReference(url: url, mediaType: "image/png")
            outputs = [.artifact(artifact)]; result = .init(artifacts: [artifact], metadata: ["fixture":"CPU"])
        default: throw DIssue("fixture unsupported")
        }
        var record = InferenceExecutionRecord(request: request,
            backend: .init(id: backendID, version: "fixture", capabilities: [request.input.capability]), budget: 50)
        record.decision = .allowOnce; record.method = .layered; record.state = .completed; record.executionStarted = true
        let capturedRecord = recordsEnabled ? record : nil // Controlled history fixture, not inference/permission evidence.
        return InferenceRun(id: request.id, events: AsyncThrowingStream { c in outputs.forEach { c.yield($0) }; c.finish() },
                            cancel: {}, outcome: { .completed(result) }, executionRecord: { capturedRecord })
    }
}
func workflowFixturePNG(width: Int = 16, height: Int = 12) throws -> Data {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5)); context.fill(.init(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage()); let data = NSMutableData()
    let target = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(target, image, nil); #expect(CGImageDestinationFinalize(target)); return data as Data
}

@Suite("M0 workflow durable lifecycle", .serialized) @MainActor
struct WorkflowLifecycleTests {
    func fixture(textRevision: String = "fixture", release: @escaping @MainActor () async -> Void = {}, prepare: @escaping @MainActor () async -> Void = {}) async throws -> (URL, ProjectStore, WorkflowFixtureEngine, WorkflowController) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("M0-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("测试.dproject"), name: "测试")
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text", imageCapability: .scalableKlein4B)
        let services = WorkflowServices(store: store, session: session, defaultIdentity: { $0 == .text ? "text:" + textRevision : "image:fixture" },
            resolveText: { await prepare(); return .init(identity: "text:" + textRevision, reference: .init(directory: root, revision: textRevision), backendID: "fixture.text", release: release) },
            resolveImage: { .init(identity: "image:fixture", reference: .init(directory: root, revision: "fixture"), backendID: "fixture.image") })
        let controller = WorkflowController(services: services); await controller.load()
        return (root, store, engine, controller)
    }

    @Test func r5ConfirmationWithoutCapturedDirectoryOnlyReconcilesExistingReceipt() async throws {
        let (root, store, engine, controller) = try await fixture()
        let directory = root.appendingPathComponent("Output")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let node = try #require(controller.registry.operation("d.value.export")).definition.makeNode()
        let name = try #require(node.parameters["fileName"]?.string)
        let service = controller.services, step = UUID()
        controller.setDestination(directory)
        // A step ID alone cannot establish where the interrupted call was authorized.
        try service.beginPlan(confirmedExportStep: step)
        let context = WorkflowExecutionContext(node: node, stepID: step, inputs: [:], recoveringBoundStep: true)
        do {
            _ = try await service.export(.data(.text("saved")), context: context)
            Issue.record("Missing checkpoint authorized a new export")
        } catch {
            #expect(DIssue.presentation(for: error)?.code == "workflow.issue.verifyExportDestination")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let receipt = try await store.exportWorkflowDatum(.text("saved"), format: "auto",
            name: name, exportID: step, directory: directory)
        let package = name + "-" + step.uuidString + ".dexport"
        let receiptURL = directory.appendingPathComponent(package).appendingPathComponent("receipt.json")
        let bytes = try Data(contentsOf: receiptURL)
        #expect(try await service.export(.data(.text("saved")), context: context) == receipt)
        await #expect(throws: ProjectStoreError.alreadyExists(package)) {
            _ = try await service.export(.data(.text("other")), context: context)
        }
        #expect(try Data(contentsOf: receiptURL) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [package])
        #expect(await engine.requests.isEmpty)
        service.clearPlanBindings()
        try await controller.close(); try await store.close()
    }

    @Test func singleNodeReservesBothCopiesOfKnownInputBeforeWritingIntent() async throws {
        let (root, store, engine, c) = try await fixture()
        c.addBlankGraph(); c.addNode(operationID: "d.value.input")
        let source = try #require(c.graph?.nodes.first?.id)
        let data = WorkflowDatum.text(String(repeating: "X", count: 32_768))
        c.setDataConfiguration(nodeID: source, value: .init(value: data))
        c.addNode(operationID: "d.value.export")
        let target = try #require(c.graph?.nodes.last?.id)
        c.connect(source: source, sourcePort: "output", target: target, targetPort: "input")
        let graph = try #require(c.graph)
        await c.run(target: source, only: false)
        try #require(c.runs.last?.status == .completed)
        let defaults = c.services.capturedModelDefaults()
        let plan = try WorkflowPlanBinding.freeze(WorkflowPlanCompiler().compile(graph, tools: [], target: target, only: true), defaults: defaults)
        var cp = WorkflowPlanCheckpoint(plan: plan)
        cp.modelDefaults = defaults
        cp.externalInputs[target] = ["input": .data(data)]
        var step = WorkflowStepRun(node: plan.steps[0].node, signature: plan.steps[0].sourceSignature ?? "")
        step.repeatRequested = true
        cp.records = [.init(address: .init(runID: cp.runID, path: [.node(target)]), step: step)]
        var intent = WorkflowRun(id: cp.runID, graph: graph, targetNodeID: target, status: .running)
        intent.planCheckpoint = cp; intent.steps = [step]
        try await c.close()
        var archive = try #require(try await store.workflowState().archive)
        archive.graphs.append(WorkflowGraph(nodes: []))
        var withIntent = archive
        withIntent.runs.append(intent)
        // Fits the intent, reserve and one input. The two additional bound copies must not fit.
        let space = 32 * 1024 * 1024 - (try ProjectStore.workflowBytes(withIntent)).count - 49_152
        archive.graphs[archive.graphs.count - 1].name += String(repeating: "z", count: space)
        _ = try await store.saveWorkflow(graphs: archive.graphs, runs: archive.runs, expectedRevision: archive.revision)
        let loaded = WorkflowController(services: c.services)
        await loaded.load(); loaded.setDestination(root)
        try #require(loaded.graph?.id == graph.id)
        await loaded.run(target: target, only: true)
        #expect(loaded.errorCode == "project.failure.workflowSnapshotSizeLimit")
        #expect(loaded.runs.count == archive.runs.count && !loaded.hasPendingSaves)
        #expect(try await store.workflowState().archive?.runs.count == archive.runs.count)
        #expect(await engine.requests.isEmpty)
        try await loaded.close(); try await store.close()
    }

    @Test func documentAndGraphRewriteShareRequestsAndDurableProvenanceWithoutHiddenGraph() async throws {
        let (root, unused, engine, _) = try await fixture(); try await unused.close()
        let suite = "D.M0.Rewrite." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let model = ModelReference(directory: root, revision: "fixture")
        let subject = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text", validateTextModel: { _ in model })
        }, settings: settings)
        let url = root.appendingPathComponent("shared-rewrite.dproject")
        await subject.createProject(at: url); await subject.createTextDocument(name: "独立会话")
        let editor = try #require(subject.text); let id = editor.editor.document.id
        let input = "清晨 👩🏽‍🎨 e\u{301}"; let instruction = "Polish this text."
        subject.editText(input, documentID: id); try await #require(subject.text).flush()
        editor.select(.init(location: 0, length: input.utf16.count), documentID: id)
        editor.instruction = instruction; await subject.registerTextModel(at: root)
        try #require(subject.errorMessage == nil && subject.textModelState != .choose && editor.canRewrite); await editor.rewrite(using: model)
        let candidate = try #require(editor.editor.candidate)
        #expect(editor.canAccept); #expect(subject.workflow == nil)
        editor.accept(); try await #require(subject.text).flush()
        #expect(await subject.requestClose()); await subject.openProject(at: url); await subject.openWorkflow()
        let c = try #require(subject.workflow)
        let archive = try #require(try await c.services.store.workflowState().archive)
        #expect(archive.graphs.isEmpty && archive.runs.isEmpty) // a shared asset is not a hidden graph
        let record = try #require(archive.assets.first { $0.reference.assetID == candidate.runID })
        #expect(record.request == candidate.request)
        let expectedDetails = try candidate.executionDetails()
        #expect(record.metadata == expectedDetails)
        #expect(try await c.services.readText(record.reference) == candidate.replacement)
        c.addExample("text"); let graph = try #require(c.graph)
        c.setParameter(nodeID: graph.nodes[0].id, key: "text", value: .text(input))
        c.setParameter(nodeID: graph.nodes[1].id, key: "instruction", value: .text(instruction))
        c.setParameter(nodeID: graph.nodes[1].id, key: "maximumOutputTokens", value: .integer(editor.editor.document.generationSettings.maximumOutputTokens))
        c.setParameter(nodeID: graph.nodes[1].id, key: "maximumPromptTokens", value: .integer(editor.editor.document.generationSettings.maximumPromptTokens))
        await c.run(target: graph.nodes[1].id, only: false)
        #expect(c.errorMessage == nil)
        let output = try #require(c.runs.last?.steps.last?.outputs["output"]?.asset)
        let graphRecord = try #require(try await c.services.store.workflowState().archive?.assets.first { $0.reference == output })
        #expect(graphRecord.request?.model == record.request?.model)
        #expect(graphRecord.request?.input == record.request?.input)
        #expect(record.request?.loadingSelection == .automatic)
        #expect(graphRecord.request?.loadingSelection == record.request?.loadingSelection)
        #expect(graphRecord.metadata["backend"] == record.metadata["backend"])
        #expect(graphRecord.metadata["operation"] == record.metadata["operation"])
        #expect(graphRecord.metadata["runID"] != record.metadata["runID"])
        #expect(await engine.requests.count == 2)
        #expect(await subject.requestClose())
    }

    @Test func futureWorkflowAndUnknownNodePreserveRawBytes() async throws {
        for variant in 0..<4 {
            let (_, store, engine, c) = try await fixture()
            c.addExample("text")
            if variant == 2 { await c.run(target: try #require(c.graph?.nodes[0].id), only: false) }
            await c.save(); let saved = await store.snapshot(); try await store.close()
            let pointer = try #require(saved.workflowSnapshot)
            let url = store.rootURL.appendingPathComponent(pointer.relativePath)
            var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            if variant == 1 {
                var graphs = try #require(raw["graphs"] as? [[String: Any]])
                var nodes = try #require(graphs[0]["nodes"] as? [[String: Any]])
                nodes[0]["operationID"] = "future.module"; nodes[0]["parameters"] = ["opaque": ["newShape": [1, 2, 3]]]
                graphs[0]["nodes"] = nodes; raw["graphs"] = graphs
            } else if variant == 2 {
                var runs = try #require(raw["runs"] as? [[String: Any]])
                var steps = try #require(runs[0]["steps"] as? [[String: Any]])
                var node = try #require(steps[0]["node"] as? [String: Any])
                node["definitionVersion"] = 999; node["opaque"] = ["must":"survive"]
                steps[0]["node"] = node; runs[0]["steps"] = steps; raw["runs"] = runs
            } else if variant == 3 {
                raw["futureMetadata"] = ["must":"survive"]
            } else { raw["version"] = 999; raw["extra"] = ["must":"survive"] }
            let bytes = try JSONSerialization.data(withJSONObject: raw, options: .sortedKeys); try bytes.write(to: url)
            var manifest = saved; manifest.workflowSnapshot = .init(generation: pointer.generation, byteCount: bytes.count,
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            try JSONEncoder().encode(manifest).write(to: store.rootURL.appendingPathComponent("project.json"))
            let reopened = try await ProjectStore.open(at: store.rootURL)
            let state = try await reopened.workflowState(); #expect(state.archive == nil); #expect(state.originalBytes == bytes)
            let second = try await reopened.workflowState(); #expect(second.archive == nil); #expect(second.originalBytes == bytes)
            var chat = try await reopened.chatState()
            let selected = ChatSession(title: "Simple conversation in a read-only project")
            chat.sessions = [selected]; chat.selectedSessionID = selected.id
            let revision = try await reopened.saveChatState(chat, expectedRevision: chat.revision)
            do {
                _ = try await reopened.chatSessionBackupPlan(sessionID: selected.id, expectedChatRevision: revision)
                Issue.record("An unreadable workflow must not become an empty dependency archive")
            } catch let issue as DIssue {
                #expect(issue.code == "chat.issue.backupWorkflowUnavailable")
                #expect(issue.reason == state.readOnlyReason)
            }
            await #expect(throws: (any Error).self) { _ = try await reopened.saveWorkflow(graphs: [], runs: [], expectedRevision: UUID()) }
            let runtime = WorkbenchSession(engine: engine, backendID: "fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
            let readonly = WorkflowController(services: WorkflowServices(store: reopened, session: runtime,
                resolveModel: { _, _ in throw DIssue("Readonly must not run") }))
            await readonly.load()
            #expect(readonly.readOnlyReason != nil && !readonly.canEditCanvas)
            let assets = await reopened.snapshot().assets
            readonly.addBlankGraph(); readonly.addExample("text"); readonly.addNode(operationID: "d.text.input")
            readonly.setParameter(nodeID: UUID(), key: "text", value: .text("blocked")); readonly.undo(); readonly.redo()
            await readonly.publishText("blocked", origin: "readonly-fixture")
            #expect(readonly.graphs.isEmpty && !readonly.canUndo && !readonly.canRedo)
            #expect(await reopened.snapshot().assets == assets)
            readonly.deactivateAfterClose()
            #expect(try Data(contentsOf: url) == bytes); try await reopened.close()
        }
    }

    @Test func pinExistingRegisteredOriginalRejectsChangedBytes() async throws {
        let (root, store, _, c) = try await fixture()
        let file = root.appendingPathComponent("reference.png"); try workflowFixturePNG(width: 512, height: 512).write(to: file)
        let documentID = try #require(await store.snapshot().documents.first?.id)
        let manifest = try await store.importImageReference(at: file, name: "reference", documentID: documentID)
        let original = try #require(manifest.assets.first)
        let before = try Data(contentsOf: store.rootURL.appendingPathComponent("project.json"))
        try workflowFixturePNG(width: 544, height: 512).write(to: store.rootURL.appendingPathComponent(original.relativePath))
        await #expect(throws: (any Error).self) { _ = try await store.pinWorkflowAsset(original.id) }
        #expect(try Data(contentsOf: store.rootURL.appendingPathComponent("project.json")) == before)
        #expect(try await store.workflowState().archive?.assets.isEmpty == true)
        try await c.close(); try await store.close()
    }

    @Test func sameConfigurationNewUpstreamVersionInvalidatesDescendants() async throws {
        let (_, store, _, c) = try await fixture(); c.addExample("template")
        let g = try #require(c.graph)
        await c.run(target: g.nodes[3].id, only: false)
        let waiting = try #require(c.runs.last?.steps.last)
        #expect(!c.isStale(waiting))
        await c.run(target: g.nodes[0].id, only: true)
        #expect(c.isStale(waiting))
        await c.decide(stepID: waiting.id, accept: true, text: "stale", candidateID: nil, acceptPartial: false)
        #expect(c.errorMessage?.contains("过期") == true)
        try await c.close(); try await store.close()
    }

    @Test func smallProgramExtensionUsesRealStoreWithoutControllerSpecialCase() async throws {
        let (_, store, engine, c) = try await fixture(); c.addExample("text")
        let input = try #require(c.graph?.nodes[0].id)
        c.setParameter(nodeID: input, key: "text", value: .text("\n  中文 👩🏽‍🎨\r\n \t\n e\u{301}\n"))
        c.addNode(operationID: "d.text.remove-blank-lines")
        let target = try #require(c.selectedNodeID)
        c.connect(source: input, sourcePort: "output", target: target, targetPort: "input")
        await c.run(target: target, only: false)
        #expect(c.errorMessage == nil); #expect(await engine.requests.isEmpty)
        let result = try #require(c.runs.last?.steps.last?.outputs["output"]?.asset)
        #expect(try await c.services.readText(result) == "  中文 👩🏽‍🎨\n e\u{301}")
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive?.runs.last?.status == .completed)
        try await reopened.close()
    }

    @Test func exportDerivedRecipeKeepsAncestryWithoutPrivatePathsAndWillNotOverwrite() async throws {
        let (root, store, _, c) = try await fixture()
        let request = InferenceRequest(model: .init(directory: root.appendingPathComponent("secret-model"), revision: "fixed-revision"),
            input: .image(.init(prompt: "actual prompt", width: 16, height: 12, steps: 4, guidanceScale: 1, seed: UInt64.max)))
        let original = try await store.publishWorkflowAsset(data: workflowFixturePNG(), mediaType: "image/png",
            metadata: .init(width: 16, height: 12), name: "source", operationID: "d.image.generate", request: request,
            details: ["privatePath": root.path])
        var node = try #require(c.registry.operation("d.image.convert")).definition.makeNode()
        node.parameters["format"] = .text("jpeg")
        let ref = try await c.services.transformImage(original.record.reference,
            context: .init(node: node, stepID: UUID(), inputs: ["input": .asset(original.record.reference)]))
        let id = UUID()
        let receipt = try await store.exportWorkflowAssets([ref], name: "recipe", exportID: id, directory: root)
        let directory = root.appendingPathComponent("recipe-" + id.uuidString + ".dexport")
        let bytes = try Data(contentsOf: directory.appendingPathComponent("recipe.json"))
        let text = try #require(String(data: bytes, encoding: .utf8))
        #expect(!text.contains(root.path)); #expect(text.contains("fixed-revision")); #expect(text.contains(String(UInt64.max)))
        #expect(!text.contains("actual prompt")); #expect(text.contains("withheld"))
        let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let history = try #require(json["provenance"] as? [[String: Any]])
        #expect(history.count == 2)
        #expect(history.last?["input"] == nil) // conversion is not falsely attributed to the generation request
        #expect((history.last?["processing"] as? [String: String])?["backgroundPolicy"] == "white")
        #expect(try await store.exportWorkflowAssets([ref], name: "recipe", exportID: id, directory: root) == receipt)
        let target = directory.appendingPathComponent("1.jpg"); let unrelated = Data("existing user file".utf8)
        try unrelated.write(to: target)
        await #expect(throws: (any Error).self) { _ = try await store.exportWorkflowAssets([ref], name: "recipe", exportID: id, directory: root) }
        #expect(try Data(contentsOf: target) == unrelated)
        try await c.close(); try await store.close()
    }
}





actor WorkflowValidationControl {
    var armed = false
    let gate = WorkflowSubmitGate()
    func arm() { armed = true }
    func validate(_ url: URL) async -> ModelReference {
        if armed { await gate.wait() }
        return .init(directory: url, revision: url.lastPathComponent)
    }
}


@Suite("Language model Call uses the existing runtime and Store", .serialized) @MainActor
struct WorkflowLanguageServicesTests {
    private let operation = WorkflowOperation(definition: .init(id: "test.language.call", title: "Language", detail: "CPU fixture",
        inputs: [], outputs: [.init("output", "Text", kinds: [.text])], fields: [
            .init("modelID", "Model", .text(multiline: false), .text(""))], modelKind: .text), execute: { c, s in
            let ref = try await s.generateLanguage(task: "Write a short garden idea.", content: nil, context: c)
            return .outputs(["output": .asset(ref)])
        })
    private func root() -> URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("language-" + UUID().uuidString + ".dproject")
    }
    @Test func freezesWithoutLeasingThenGeneratesWithoutRewriteDraftAndReleases() async throws {
        let store = try await ProjectStore.create(at: root(), name: "language")
        let before = await store.snapshot().draft
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "text")
        var acquired = 0, released = 0
        let registry = try WorkflowRegistry(operations: [operation])
        let service = WorkflowServices(store: store, session: session, registry: registry, defaultIdentity: { _ in "text:chosen" }) { kind, identity in
            #expect(kind == .text); #expect(identity == "text:chosen"); acquired += 1
            return .init(identity: identity, reference: .init(directory: store.rootURL), backendID: "text", release: { released += 1 })
        }
        let graph = service.freezeModels(in: .init(nodes: [operation.definition.makeNode()]))
        #expect(acquired == 0)
        try service.beginPlan()
        let result = try await service.executeCall(.init(node: graph.nodes[0], stepID: UUID(), inputs: [:]))
        guard case .outputs(let outputs) = result, let ref = outputs["output"]?.asset else { Issue.record("Missing text"); return }
        #expect(try await service.readText(ref).contains("花园"))
        #expect(acquired == 1 && released == 1)
        #expect(await store.snapshot().draft == before)
        let request = try #require(await engine.requests.first)
        guard case .text(let text) = request.input else { Issue.record("wrong modality"); return }
        #expect(text.prompt == "Write a short garden idea.")
        #expect(try await store.workflowState().archive?.assets.first?.request == request)
        try await store.close()
    }
    @Test func publicationRetryDoesNotResolveUnavailableModelOrRegenerate() async throws {
        let store = try await ProjectStore.create(at: root(), name: "save retry")
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        var acquired = 0
        let service = WorkflowServices(store: store, session: session, registry: try .init(operations: [operation])) { _, identity in
            acquired += 1
            guard acquired == 1 else { throw DIssue("Model volume is unavailable on retry") }
            return .init(identity: identity, reference: .init(directory: store.rootURL), backendID: "text")
        }
        let moved = store.rootURL.appendingPathExtension("temporarily-unavailable")
        await engine.configure(action: { try FileManager.default.moveItem(at: store.rootURL, to: moved) })
        var node = operation.definition.makeNode(); node.parameters["modelID"] = .text("text:frozen")
        let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: [:])
        try service.beginPlan()
        do { _ = try await service.executeCall(context); Issue.record("Expected save failure") }
        catch { #expect(error is WorkflowSaveFailure) }
        #expect(service.hasPendingSaves)
        try FileManager.default.moveItem(at: moved, to: store.rootURL)
        try service.beginPlan()
        _ = try await service.executeCall(context)
        #expect(!service.hasPendingSaves)
        #expect(acquired == 1)
        #expect(await engine.requests.count == 1)
        #expect(await store.snapshot().assets.count == 1)
        try await store.close()
    }
    @Test func verifiedIntegrityFailureIsNotHiddenByConcurrentCancellation() async throws {
        let store = try await ProjectStore.create(at: root(), name: "integrity")
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        var released = 0
        let service = WorkflowServices(store: store, session: session, registry: try .init(operations: [operation])) { _, identity in
            .init(identity: identity, reference: .init(directory: store.rootURL), backendID: "text", release: { released += 1 })
        }
        await engine.configure(action: { await service.cancel() }, failure: .inputIntegrityChanged("controlled protected input change"))
        var node = operation.definition.makeNode(); node.parameters["modelID"] = .text("text:frozen")
        try service.beginPlan()
        do { _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:])); Issue.record("Integrity lost") }
        catch { #expect(error as? InferenceFailure == .inputIntegrityChanged("controlled protected input change")) }
        #expect(released == 1)
        #expect(service.activity.current?.phase == "failed" && service.activity.current?.finished == true)
        #expect(await store.snapshot().assets.isEmpty)
        try await store.close()
    }
    @Test func unconfirmedCleanupIsNotHiddenByConcurrentCancellation() async throws {
        let store = try await ProjectStore.create(at: root(), name: "integrity")
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        var released = 0
        let service = WorkflowServices(store: store, session: session, registry: try .init(operations: [operation])) { _, identity in
            .init(identity: identity, reference: .init(directory: store.rootURL), backendID: "text", release: { released += 1 })
        }
        await engine.configure(action: { await service.cancel() }, failure: .resourceCleanupUnconfirmed("controlled process group uncertainty"))
        var node = operation.definition.makeNode(); node.parameters["modelID"] = .text("text:frozen")
        try service.beginPlan()
        do { _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:])); Issue.record("Cleanup uncertainty hidden") }
        catch { #expect(error as? InferenceFailure == .resourceCleanupUnconfirmed("controlled process group uncertainty")) }
        #expect(released == 1)
        #expect(service.activity.current?.phase == "failed" && service.activity.current?.finished == true)
        #expect(await store.snapshot().assets.isEmpty)
        try await store.close()
    }
    @Test func explicitValueExportFormatsUseActualServiceRoute() async throws {
        let store = try await ProjectStore.create(at: root(), name: "export formats")
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, _ in throw DIssue("No model needed") }
        service.destination = store.rootURL.deletingLastPathComponent()
        let ref = try await store.publishWorkflowAsset(data: workflowFixturePNG(), mediaType: "image/png", metadata: .init(width: 16, height: 12), name: "image", operationID: "fixture").record.reference
        var node = try #require(WorkflowRegistry.standard.operation("d.value.export")).definition.makeNode()
        node.parameters["format"] = .text("midi")
        for value in [WorkflowValue.asset(ref), .data(.asset(ref))] {
            do { _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: ["input": value])); Issue.record("PNG became MIDI") } catch {}
        }
        node.parameters["format"] = .text("json")
        for value in [WorkflowValue.asset(ref), .data(.asset(ref))] {
            let result = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: ["input": value]))
            guard case .outputs(let outputs) = result, case .receipt(let receipt)? = outputs["output"] else { Issue.record("No receipt"); continue }
            #expect(receipt.names.contains("1.json")); #expect(!receipt.names.contains("1.png"))
        }
        #expect(await engine.requests.isEmpty)
        try await store.close()
    }
    @Test func corruptAudioPublicationIsTerminalNotSaveRetry() async throws {
        let store = try await ProjectStore.create(at: root(), name: "corrupt audio")
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, _ in throw DIssue("No model needed") }
        let node = WorkflowNode(operationID: "d.music.render", title: "corrupt")
        do {
            _ = try await service.publishMedia(Data("bad wave".utf8), mediaType: "audio/wav", parents: [],
                context: .init(node: node, stepID: UUID(), inputs: [:]))
            Issue.record("Corrupt media published")
        } catch { #expect(!(error is WorkflowSaveFailure)) }
        #expect(!service.hasPendingSaves)
        #expect(await store.snapshot().assets.isEmpty)
        try await store.close()
    }
    @Test func wrongModelIdentityAndCancellationAfterResolveReleaseWithoutSubmitting() async throws {
        for mismatch in [false, true] {
            let store = try await ProjectStore.create(at: root(), name: "model guard")
            let engine = WorkflowFixtureEngine(directory: store.artifactDirectory), gate = WorkflowSubmitGate()
            let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
            var released = 0
            let service = WorkflowServices(store: store, session: session, registry: try .init(operations: [operation])) { _, identity in
                if !mismatch { await gate.wait() }
                return .init(identity: mismatch ? "other" : identity, reference: .init(directory: store.rootURL), backendID: "text", release: { released += 1 })
            }
            var node = operation.definition.makeNode(); node.parameters["modelID"] = .text("text:frozen")
            try service.beginPlan()
            let work = Task { try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:])) }
            if !mismatch {
                try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await gate.entered }
                #expect(await gate.entered)
                await service.cancel(); await gate.open()
            }
            do { _ = try await work.value; Issue.record("Invalid admission succeeded") } catch {}
            #expect(released == 1)
            #expect(await engine.requests.isEmpty)
            #expect(await store.snapshot().assets.isEmpty)
            try await store.close()
        }
    }
}

extension WorkflowLifecycleTests {
    @Test func canvasInsertionSelectionVersionTagsAndUndoAreSafe() async throws {
        let (_, store, engine, c) = try await fixture()
        let published = try await store.publishWorkflowAsset(data: Data("原始素材 👩🏽‍🎨".utf8), mediaType: "text/plain", name: "参考", operationID: "test.input")
        await c.load(); c.addBlankGraph(name: "A")
        let project = try #require(c.projectID)
        let old = try #require(c.canvasInsertionTarget())
        c.addBlankGraph(name: "B")
        await c.addAssetNode(projectID: project, assetID: published.asset.id, x: 30, y: 40, target: old)
        #expect(c.graph?.nodes.isEmpty == true)
        let target = try #require(c.canvasInsertionTarget())
        await c.addAssetNode(projectID: UUID(), assetID: published.asset.id, x: 30, y: 40, target: target)
        #expect(c.graph?.nodes.isEmpty == true)
        await c.addAssetNode(projectID: project, assetID: published.asset.id, x: 30, y: 40, target: target)
        let node = try #require(c.selectedNode)
        #expect(node.assetReference == published.record.reference)
        let revision = try #require(c.rootGraph?.revision)
        c.moveNodes([.init(nodeID: node.id, x: -150, y: -120)], target: try #require(c.canvasInsertionTarget()))
        #expect(c.graph?.layout.first?.x == -150)
        #expect(c.graph?.layout.first?.y == -120)
        #expect(c.rootGraph?.revision == revision)
        c.undo(); #expect(c.graph?.layout.first?.x == 30)
        c.redo(); #expect(c.graph?.layout.first?.x == -150)
        let instance = try #require(c.projectInstanceID)
        try #require(c.canEditCanvas && c.availableAssets.contains { $0.id == published.asset.id })
        _ = try await store.updateAsset(id: published.asset.id, tags: [" 灵感 ", "👩🏽‍🎨"])
        await c.refreshAvailableAssets(instanceID: instance)
        #expect(c.availableAssets.first?.tags == ["灵感", "👩🏽‍🎨"])
        #expect(try await c.preview(published.record.reference) == Data("原始素材 👩🏽‍🎨".utf8))
        await c.save(); try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(await reopened.snapshot().assets.first?.tags == ["灵感", "👩🏽‍🎨"])
        #expect(try await reopened.workflowState().archive?.graphs.last?.layout.first?.x == -150)
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
    }

}

// D-LIMITED-REPAIR-20261011: production Store publication with a controlled
// return boundary; fixtures never open a user's project or execute a real model.
extension WorkflowLifecycleTests {
    func waitForRepairGate(_ gate: WorkflowSubmitGate) async throws {
        for _ in 0..<2000 {
            if await gate.entered { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Publication did not reach its controlled boundary")
        throw DIssue("Timed out waiting for publication")
    }

    @Test func textPublicationKeepsLayoutAndUsesTheCapturedInternalBody() async throws {
        let (_, store, _, c) = try await fixture()
        c.addLanguageExample(.data)
        let map = try #require(c.graph?.nodes.first { $0.operationID == "d.control.map" })
        c.openBody(nodeID: map.id, slot: "body")
        let body = try #require(c.graph), target = try #require(c.canvasInsertionTarget())
        #expect(!target.path.isEmpty)
        let gate = WorkflowSubmitGate(); c.afterTextPublication = { await gate.wait() }
        let publish = Task { await c.publishText("nested", origin: "fixture", target: target) }
        try await waitForRepairGate(gate)
        let node = try #require(body.nodes.first)
        c.moveNodes([.init(nodeID: node.id, x: 913, y: 417)], target: try #require(c.canvasInsertionTarget()))
        let before = try #require(c.graph)
        await gate.open(); await publish.value
        #expect(c.errorMessage == nil)
        #expect(c.graph?.id == body.id)
        #expect(c.graph?.nodes.count == before.nodes.count + 1)
        #expect(c.graph?.layout.first { $0.nodeID == node.id }?.x == 913)
        let saved = try #require(c.graph?.nodes.last?.assetReference)
        #expect(try await store.workflowText(saved) == "nested")
        c.undo(); #expect(c.graph == before)
        c.redo(); #expect(c.graph?.nodes.last?.assetReference == saved)
        // A second request from the internal body cannot fall into the outer graph.
        let gate2 = WorkflowSubmitGate(); c.afterTextPublication = { await gate2.wait() }
        let second = Task { await c.publishText("stay saved", origin: "fixture") }
        try await waitForRepairGate(gate2)
        c.closeBody(); let outer = c.graphs
        await gate2.open(); await second.value
        #expect(c.graphs == outer && c.errorMessage?.contains("已保存") == true)
        try await c.close(); try await store.close()
    }

}






actor A2DirectoryValidationProbe {
    private(set) var count = 0
    private var blockedURL: URL?
    let gate = WorkflowSubmitGate()
    func block(_ url: URL) { blockedURL = url }
    func validate(_ url: URL, revision: String) async -> ModelReference {
        count += 1
        if url == blockedURL { await gate.wait() }
        return .init(directory: url, revision: revision)
    }
}

extension WorkflowLifecycleTests {
    @MainActor final class ImageRepairProbe {
        var selected: ModelID?
        var executable: UUID?
        var modelAvailable = true
        var resolutions = 0
        var releases = 0
        var cancelOnProgress = false
        var failSaveOnProgress = false
    }

    @MainActor struct ImageRepairFixture: Sendable {
        let root: URL
        let source: ProjectStore
        let destination: ProjectStore
        let engine: WorkflowFixtureEngine
        let controller: WorkflowController
        let probe: ImageRepairProbe
        let nodeID: UUID
        var moved: URL { destination.rootURL.appendingPathExtension("unavailable") }

        func backendPNG(attemptID: UUID) throws -> Data {
            let folders = try FileManager.default.contentsOfDirectory(at: source.artifactDirectory, includingPropertiesForKeys: nil)
            let folder = try #require(folders.first { $0.lastPathComponent.hasPrefix(attemptID.uuidString + "-") })
            let data = try Data(contentsOf: folder.appendingPathComponent("image.png"))
            let image = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            #expect(CGImageSourceGetStatus(image) == .statusComplete)
            #expect(CGImageSourceGetCount(image) == 1)
            return data
        }

        func restoreDestination() throws {
            if FileManager.default.fileExists(atPath: moved.path) {
                try FileManager.default.moveItem(at: moved, to: destination.rootURL)
            }
        }
    }

    func imageRepairFixture(count: Int, installed: Bool = false, resolveGate: WorkflowSubmitGate? = nil) async throws -> ImageRepairFixture {
        let (root, source, engine, original) = try await fixture()
        try await original.close()
        let destination = try await ProjectStore.create(at: root.appendingPathComponent("image-recovery.dproject"), name: "image recovery")
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {},
            validateModel: { _ in }, imageCapability: .scalableKlein4B).borrowed(artifactStore: source)
        let spec = try #require(DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" })
        let testIdentity = installed ? Self.installedImageIdentity : "image:frozen"
        let probe = ImageRepairProbe()
        let service = WorkflowServices(store: destination, session: session,
            installationBookmark: { _ in probe.selected }) { kind, identity in
            probe.resolutions += 1
            #expect(kind == .image && identity == testIdentity)
            if let resolveGate { await resolveGate.wait() }
            guard probe.modelAvailable else { throw DIssue("controlled image model unavailable") }
            return .init(identity: identity, reference: .init(directory: root, revision: installed ? spec.executionRevision : "fixture", installationID: probe.executable),
                backendID: installed ? spec.engine.id : "fixture.image", installationID: probe.selected,
                imageRecipe: .klein(capability: .scalableKlein4B), release: { probe.releases += 1 })
        }
        let c = WorkflowController(services: service); await c.load()
        c.addBlankGraph(name: "Image repair")
        c.addNode(operationID: "d.image.generate")
        let node = try #require(c.selectedNodeID)
        c.setParameter(nodeID: node, key: "modelID", value: .text(testIdentity))
        c.setParameter(nodeID: node, key: "promptText", value: .text("frozen image prompt"))
        c.setParameter(nodeID: node, key: "count", value: .integer(count))
        return .init(root: root, source: source, destination: destination, engine: engine, controller: c, probe: probe, nodeID: node)
    }

    @Test(arguments: ["d.video.generate", "d.music.generate", "d.model.language"])
    func r53RecipePortsAndMissingParameters(_ operation: String) async throws {
        let (_, store, engine, c) = try await fixture()
        let definition = try #require(c.registry.operation(operation)?.definition)
        var node = definition.makeNode()
        let isText = operation == "d.model.language"
        let key = isText ? "task" : "promptText"
        let identity = try #require(definition.modelKind?.rawValue).appending(":fixture")
        node.parameters["modelID"] = .text(identity)
        node.parameters[key] = .text("Moon")
        let p = node.parameters
        let pin = QuickRecipeInstallation(identity: identity, selected: UUID(), executable: UUID(), revision: "fixture")
        let seed = p["seed"]?.string.flatMap(UInt64.init)
        let kind: WorkflowDataKind, input: InferenceInput
        switch operation {
        case "d.video.generate":
            kind = .video
            input = .video(.init(prompt: "Moon", negativePrompt: "", width: try #require(p["width"]?.integer),
                height: try #require(p["height"]?.integer), frameCount: try #require(p["frameCount"]?.integer),
                frameRate: try WorkflowVideoDraftParameters.frameRate(p), steps: try #require(p["steps"]?.integer),
                guidanceScale: Float(try #require(p["guidance"]?.decimal)),
                scheduleShift: Float(try #require(p["scheduleShift"]?.decimal)), seed: try #require(seed),
                executionProfile: VideoExecutionCapability.wan21.profile))
        case "d.music.generate":
            kind = .audio
            input = .audio(.init(operation: .generate, prompt: "Moon", durationSeconds: 4, seed: try #require(seed), steps: 1))
        default:
            kind = .text
            input = .text(.init(prompt: "Moon", seed: seed))
        }
        let ref = WorkflowAssetReference(projectID: UUID(), assetID: UUID(), kind: kind, sha256: String(repeating: "a", count: 64))
        let step = UUID()
        let record = WorkflowAssetRecord(reference: ref, parents: [], operationID: operation, stepID: step)
        func graph(_ node: WorkflowNode) throws -> WorkflowGraph {
            let run = QuickRunRecord(id: step, draft: .init(id: operation, node: node), createdAt: Date(),
                installationID: pin.selected, status: .completed,
                outputs: isText ? ["raw": .asset(ref), "output": .data(.text("final"))] : ["output": .asset(ref)],
                candidates: [], issue: nil)
            return try c.recipeGraph(run, record: record, input: input, mapping: [:], installation: pin, name: "Moon")
        }
        let flow = try graph(node)
        #expect(flow.nodes.map(\.operationID) == ["d.text.input", operation, "d.asset.preview"])
        #expect(flow.nodes[1].parameters == p && flow.nodes[2].parameters["kind"] == .text("auto"))
        #expect(WorkflowRegistry.standard.inferredContainerKinds(in: flow)[flow.nodes[2].id] == [kind])
        #expect(flow.connections.last?.sourcePort == "output")
        node.parameters.removeValue(forKey: key)
        #expect(throws: QuickRecipeFailure.incompleteParameters) { try graph(node) }
        #expect(await engine.requests.isEmpty)
        try await c.close()
        try await store.close()
    }

    @Test(arguments: ["success", "failure", "cancel"])
    func ordinaryImageOutcomesKeepExistingControllerSemantics(mode: String) async throws {
        let f = try await imageRepairFixture(count: 1); let c = f.controller
        if mode == "failure" {
            await f.engine.configure(action: { throw DIssue("ordinary image fixture failure") })
        } else if mode == "cancel" { await f.engine.configure(action: { await c.cancel() }) }
        await c.run(target: f.nodeID, only: false)
        let step = try #require(c.runs.last?.steps.last)
        if mode == "success" {
            #expect(c.runs.last?.status == .completed && step.status == .completed)
            #expect(step.outputs["output"]?.candidates.first?.asset != nil)
            #expect(await f.destination.snapshot().assets.count == 1)
        } else if mode == "failure" {
            #expect(step.status == .partial)
            #expect(step.outputs["output"]?.candidates.first?.error?.contains("ordinary image fixture failure") == true)
            #expect(await f.destination.snapshot().assets.isEmpty)
        } else {
            #expect(c.runs.last?.status == .cancelled && step.status == .cancelled && c.errorMessage == nil)
            #expect(await f.destination.snapshot().assets.isEmpty)
        }
        #expect(await f.engine.requests.count == 1)
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(!c.hasPendingSaves)
        try await c.close(); try await f.destination.close(); try await f.source.close()
    }
}











extension WorkflowLifecycleTests {
    func containerFixture(autoCollect: Bool = false) async throws -> (ProjectStore, WorkflowFixtureEngine, WorkflowController, WorkflowNode, WorkflowNode, UUID) {
        let (_, store, engine, controller) = try await fixture()
        var input = try #require(controller.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("full frozen value"))
        var a = try #require(controller.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        if autoCollect { a.collectionRule = .init(folderID: UUID()) }
        let b = try #require(controller.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let graph = WorkflowGraph(nodes: [input, a, b], connections: [.init(sourceNode: input.id, targetNode: a.id), .init(sourceNode: a.id, targetNode: b.id)])
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision)
        await controller.load(); await controller.initializeAssetCollection()
        let stage = try await controller.createBatchStage(selection: .through(b.id), pins: [], repetitions: 2, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await controller.runBatchStage(stage)
        try #require(controller.errorMessage == nil, Comment(rawValue: controller.errorMessage ?? ""))
        return (store, engine, controller, a, b, stage)
    }

}

















extension WorkflowLifecycleTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_B4_NATIVE_FIXTURE"] != nil))
    func b4PrepareNativeProgramProject() async throws {
        let (_, store, engine, c) = try await fixture()
        var graphs: [WorkflowGraph] = []
        for (kind, title) in [(WorkflowHumanTaskKind.approve, "B4 判断 Decision"), (.editText, "B4 内容 Content"), (.singleChoice, "B4 单选 Choice"), (.multipleChoice, "B4 多选 Choices")] {
            var input = try #require(c.registry.operation("d.value.input")).definition.makeNode(); input.title = "材料 / Materials"
            var human = try #require(c.registry.operation("d.control.human")).definition.makeNode(); human.title = title
            human.parameters["kind"] = .text(kind.rawValue); human.parameters["instruction"] = .text("B4 专属测试 · Review the sample")
            let list = WorkflowDatum.list(element: .text, items: [.init(id: "A", value: .text("First sample")), .init(id: "B", value: .text("Second sample"))])
            input.dataConfiguration = .init(value: [.singleChoice, .multipleChoice].contains(kind) ? list : .text("B4 sample text"))
            switch kind {
            case .approve: human.dataConfiguration = .init(schema: .boolean)
            case .singleChoice: human.dataConfiguration = .init(schema: .record([.init("id", .text), .init("value", .text)]))
            case .multipleChoice: human.dataConfiguration = .init(schema: .list(.text))
            default: human.dataConfiguration = .init(schema: .text)
            }
            var end = try #require(c.registry.operation("d.value.return")).definition.makeNode(); end.title = "输出 / Output"
            graphs.append(.init(name: title, nodes: [input,human,end], connections: [.init(sourceNode: input.id, targetNode: human.id), .init(sourceNode: human.id, targetNode: end.id)], layout: [.init(nodeID: input.id,x:40,y:140),.init(nodeID:human.id,x:350,y:140),.init(nodeID:end.id,x:660,y:140)]))
        }
        let controls = try WorkflowLanguageExamples.make(.data)
        graphs.append(controls.graph)
        var tools = controls.tools
        let followup = ProcessInfo.processInfo.environment["D_B4_FOLLOWUP_FIXTURE"] == "1"
        if followup {
            var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
            input.title = "B4 音符样本 / Sample notes"
            input.dataConfiguration = .init(value: try WorkflowNoteSequence(clock: .seconds,
                notes: [.init(id: "note-A", pitch: 60, start: 0, end: 1, velocity: 0.7)], duration: 2).datum())
            var human = try #require(c.registry.operation("d.control.human")).definition.makeNode()
            human.title = "B4 编辑音乐内容 / Edit music content"
            human.parameters["kind"] = .text("editMusic")
            human.dataConfiguration = .init(schema: WorkflowNoteSequence.schema(clock: .seconds))
            let end = try #require(c.registry.operation("d.value.return")).definition.makeNode()
            graphs.append(.init(name: "B4 音乐内容 Music", nodes: [input, human, end],
                connections: [.init(sourceNode: input.id, targetNode: human.id), .init(sourceNode: human.id, targetNode: end.id)],
                layout: [.init(nodeID: input.id, x: 40, y: 140), .init(nodeID: human.id, x: 350, y: 140), .init(nodeID: end.id, x: 660, y: 140)]))
            let existing = try WorkflowLanguageExamples.make(.images)
            let tool = try #require(existing.tools.first)
            tools += existing.tools
            var invoke = try #require(c.registry.operation("d.control.invoke")).definition.makeNode()
            invoke.title = "B4 固定版本 / Fixed version"
            invoke.control = .invoke(.init(id: tool.id, version: tool.version, digest: try WorkflowPlanCompiler.digest(tool)))
            graphs.append(.init(name: "B4 固定工具 Fixed tool", nodes: [invoke], layout: [.init(nodeID: invoke.id, x: 300, y: 180)]))
        }
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: graphs, runs: [], expectedRevision: initial.revision, tools: tools)
        await c.load(); #expect(c.graphs.count == (followup ? 7 : 5))
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
        let destination = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_B4_NATIVE_FIXTURE"]))
        try FileManager.default.copyItem(at: store.rootURL, to: destination)
    }
}



extension WorkflowLifecycleTests {
    @Test(arguments: [false, true])
    func coldInterruptionCarriesStablePresentation(unpublished: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("preserved"))
        let graph = WorkflowGraph(nodes: [input])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(input.id), pins: [], repetitions: 1,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        var saved = try #require(try await store.workflowState().archive)
        saved.runs[0].status = unpublished ? .saving : .running
        saved.runs[0].steps[0].status = unpublished ? .saving : .running
        saved.runs[0].planCheckpoint?.state = unpublished ? .saving : .running
        saved.runs[0].planCheckpoint?.records[0].step.status = unpublished ? .saving : .running
        saved.batchStages?[0].state = .running
        saved.batchStages?[0].attempts[0].state = unpublished ? .savingBlocked : .dispatched
        _ = try await store.saveWorkflow(graphs: saved.graphs, runs: saved.runs, expectedRevision: saved.revision,
            batchStages: saved.batchStages, containerSubmissions: saved.containerSubmissions, collectionRequests: saved.collectionRequests)
        c.deactivateAfterClose()
        let cold = WorkflowController(services: c.services); await cold.load()
        let run = try #require(cold.runs.first)
        let code = unpublished ? "workflow.failure.unpublishedResultInterrupted" : "workflow.failure.previousProcessStopped"
        #expect(run.status == .interrupted)
        #expect(run.steps[0].errorCode == code)
        #expect(run.planCheckpoint?.records[0].step.errorCode == code)
        #expect(run.steps[0].node == saved.runs[0].steps[0].node)
        #expect(await engine.requests.isEmpty)
        try await cold.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    static var installedImageIdentity: String {
        "image:" + DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" }!.workflowRevision
    }
}
