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

extension WorkflowLifecycleTests {
    @Test func groupMoveIsOneUndoAndDoesNotChangeRequestsOrAcceptStaleTargets() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text")
        let before = try #require(c.graph)
        let nodes = Array(before.nodes.prefix(2)); try #require(nodes.count == 2)
        let target = try #require(c.canvasInsertionTarget())
        let moves = nodes.enumerated().map { WorkflowLayout(nodeID: $0.element.id, x: Double($0.offset * 320 - 100), y: 500) }
        c.moveNodes(moves, target: target)
        let moved = try #require(c.graph)
        #expect(moved.revision == before.revision && moved.nodes == before.nodes && moved.connections == before.connections)
        #expect(moves.allSatisfy { moved.layout.contains($0) })
        c.undo(); #expect(c.graph == before)
        c.redo(); #expect(c.graph == moved)
        c.moveNodes([.init(nodeID: UUID(), x: 3, y: 4)], target: target)
        c.moveNodes([.init(nodeID: nodes[0].id, x: .nan, y: 4)], target: target)
        c.moveNodes([moves[0], moves[0]], target: target)
        #expect(c.graph == moved)
        c.externalOperationBusy = { true }; c.moveNodes([.init(nodeID: nodes[0].id, x: 0, y: 0)], target: target)
        #expect(c.graph == moved); c.externalOperationBusy = { false }
        c.setParameter(nodeID: nodes[0].id, key: "text", value: .text("changed"))
        let changed = c.graph
        c.moveNodes(moves, target: target); #expect(c.graph == changed)
        try await c.saveExplicitEdits()
        let archive = try #require(try await store.workflowState().archive)
        #expect(archive.graphs == c.graphs && archive.runs.isEmpty && archive.assets.isEmpty)
        try await c.close(); try await store.close()
    }

    @Test func explicitHistoricalScopeUsesChosenOldOutputAndSurvivesReopen() async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("原始 👩🏽‍🎨 e\u{301}"))
        let middle = try #require(WorkflowRegistry.standard.operation("d.value.return")).definition.makeNode()
        let end = try #require(WorkflowRegistry.standard.operation("d.value.return")).definition.makeNode()
        let graph = WorkflowGraph(nodes: [input, middle, end], connections: [
            .init(sourceNode: input.id, targetNode: middle.id), .init(sourceNode: middle.id, targetNode: end.id)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        await c.runScoped(.through(end.id), pins: [], expectedGraphID: graph.id, expectedRevision: graph.revision)
        try #require(c.errorMessage == nil)
        let old = try #require(c.runs.last)
        let call = try #require(old.planCheckpoint?.records.first { $0.step.node.id == middle.id })
        c.setDataConfiguration(nodeID: input.id, value: .init(value: .text("新内容")))
        let edited = try #require(c.graph)
        let pin = WorkflowHistoricalInput(destinationNodeID: end.id, destinationPort: "input",
            sourceCall: .init(address: call.address, stepID: call.step.id), sourcePort: "output")
        await c.runScoped(.only(end.id), pins: [pin], expectedGraphID: edited.id, expectedRevision: edited.revision)
        try #require(c.errorMessage == nil)
        let result = try #require(c.runs.last)
        #expect(result.steps.count == 1)
        #expect(result.steps[0].outputs["output"] == .data(.text("原始 👩🏽‍🎨 e\u{301}")))
        #expect(c.runs.first == old)
        #expect(c.graph == edited)
        #expect(c.presentationStatus(for: end.id)?.comparison == .matching)
        c.setDataConfiguration(nodeID: input.id, value: .init(value: .text("new upstream after pin")))
        #expect(c.presentationStatus(for: end.id)?.comparison == .matching)
        c.setDataConfiguration(nodeID: end.id, value: .init(value: .text("changed target")))
        #expect(c.presentationStatus(for: end.id)?.comparison == .changed)
        c.undo(); c.undo()
        #expect(c.graph == edited && c.presentationStatus(for: end.id)?.comparison == .matching)
        #expect(await engine.requests.isEmpty)
        await c.runScoped(.only(end.id), pins: [pin], expectedGraphID: graph.id, expectedRevision: graph.revision)
        #expect(c.errorMessage != nil && c.runs.count == 2)
        let archive = try #require(try await store.workflowState().archive)
        var forged = result
        forged.steps = []; forged.status = .queued
        forged.planCheckpoint?.records = []; forged.planCheckpoint?.state = .ready
        forged.planCheckpoint?.outputs = [:]
        forged.planCheckpoint?.externalInputs[end.id] = ["input": .data(.text("forged"))]
        await #expect(throws: (any Error).self) {
            _ = try await store.saveWorkflow(graphs: archive.graphs, runs: [old, forged], expectedRevision: archive.revision)
        }
        #expect(try await store.workflowState().archive == archive)
        await #expect(throws: (any Error).self) {
            _ = try await store.saveWorkflow(graphs: archive.graphs, runs: [result], expectedRevision: archive.revision)
        }
        try await c.close(); let url = store.rootURL; try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowState().archive?.runs == archive.runs)
        try await reopened.close()
    }

    @Test func controllerExtractionPersistsBoundaryMappingsAcrossStoreReopen() async throws {
        let (_, store, engine, controller) = try await fixture()
        controller.addBlankGraph(name: "Boundary fixture")
        controller.addNode(operationID: "d.value.input")
        let input = try #require(controller.selectedNode)
        controller.setDataConfiguration(nodeID: input.id, value: .init(value: .text("原件 e\u{301} 👩🏽‍🎨")))
        controller.addNode(operationID: "d.value.return")
        let middle = try #require(controller.selectedNode)
        controller.addNode(operationID: "d.value.return")
        let output = try #require(controller.selectedNode)
        controller.connect(source: input.id, sourcePort: "output", target: middle.id, targetPort: "input")
        controller.connect(source: middle.id, sourcePort: "output", target: output.id, targetPort: "input")
        try await controller.saveExplicitEdits()
        let original = try #require(controller.graph)
        let oldPointer = try #require(await store.snapshot().workflowSnapshot)
        let oldFile = store.rootURL.appendingPathComponent(oldPointer.relativePath)
        let originalBytes = try Data(contentsOf: oldFile)
        controller.selectedNodeIDs = [middle.id]
        controller.extractSelection(name: "Round trip tool", inputs: [.init(name: "content", schema: .text,
            sourceNode: input.id, sourcePort: "output")], outputs: [.init(name: "answer", nodeID: middle.id, schema: .text)],
            expectedGraphID: original.id, expectedRevision: original.revision)
        #expect(controller.errorMessage == nil)
        let extracted = try #require(controller.graph), tool = try #require(controller.tools.last)
        let invocation = try #require(controller.selectedNodeID)
        try await controller.saveExplicitEdits()
        try await controller.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let archive = try #require(try await reopened.workflowState().archive)
        #expect(archive.graphs.first { $0.id == extracted.id } == extracted)
        #expect(archive.tools?.last == tool)
        #expect(tool.graph.nodes.contains { $0.id == middle.id && $0.parameters == middle.parameters })
        let plan = try WorkflowPlanCompiler().compile(extracted, tools: archive.tools ?? [], target: output.id)
        guard case .invoke(let reference, let body) = plan.steps.first(where: { $0.id == invocation })?.kind else {
            Issue.record("Reopened invocation not compiled"); try await reopened.close(); return
        }
        #expect(reference.digest == (try WorkflowPlanCompiler.digest(tool)))
        #expect(body.interface.inputs.map(\.name) == ["content"])
        #expect(body.interface.outputs.map(\.name) == ["answer"])
        #expect(try Data(contentsOf: oldFile) == originalBytes)
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
    }

    @Test func devLoadingChoiceReachesEngineFromQuickAndCanvasAndReopens() async throws {
        let (root, store, engine, original) = try await fixture()
        try await original.close() // Retire the empty fixture owner before a new Canvas owns this Store.
        let session = WorkbenchSession(engine: engine, backendID: "fixture.dev",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        func services(for owner: ProjectStore) -> WorkflowServices {
            WorkflowServices(store: owner, session: session, resolveModel: { kind, identity in
                #expect(kind == .image && identity == "image:dev")
                return .init(identity: identity, reference: .init(directory: root, revision: "dev-fixture"),
                    backendID: "fixture.dev", operationID: WorkflowModelRoutes.fluxDev,
                    imageRecipe: .fluxDev(capability: .flux2Dev))
            })
        }
        let quick = QuickGenerationController(store: store) { services(for: store) }
        await quick.load(); quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        let draftID = try #require(quick.draft?.id)
        let canvas = WorkflowController(services: services(for: store)); await canvas.load()
        canvas.addNode(operationID: WorkflowModelRoutes.fluxDev)
        let nodeID = try #require(canvas.selectedNodeID)
        let parameters: [String: WorkflowScalar] = ["modelID": .text("image:dev"),
            "promptText": .text("Unchanged full Dev prompt"), "width": .integer(256), "height": .integer(256),
            "steps": .integer(50), "guidance": .decimal(4), "seed": .text("42"),
            "count": .integer(1), "memoryBudgetGiB": .integer(2)]
        for (key, value) in parameters {
            quick.setParameter(key, value: value, draftID: draftID)
            canvas.setParameter(nodeID: nodeID, key: key, value: value)
        }
        for (index, strategy) in [ImageLoadingStrategy.staged, .ssdLayered].enumerated() {
            quick.setParameter("loadingStrategy", value: .text(strategy.rawValue), draftID: draftID)
            canvas.setParameter(nodeID: nodeID, key: "loadingStrategy", value: .text(strategy.rawValue))
            #expect(quick.definition?.fields.first { $0.id == "loadingStrategy" }?.kind == .choice(["automatic", "staged", "ssdLayered"]))
            #expect(quick.canStart)
            quick.start(); await quick.waitForCompletion()
            await canvas.run(target: nodeID, only: false)
            let requests = await engine.requests
            #expect(requests.count == (index + 1) * 2)
            for request in requests.suffix(2) {
                guard let image = try request.input.frozenImage() else { Issue.record("Expected image request"); continue }
                #expect(image.loadingStrategy == strategy && image.executionProfile == ImageExecutionCapability.flux2Dev.profile)
                #expect(image.prompt == "Unchanged full Dev prompt" && image.steps == 50 && image.guidanceScale == 4 && image.seed == 42)
                #expect(request.model.revision == "dev-fixture" && request.memoryBudgetBytes == 2 * 1_024 * 1_024 * 1_024)
            }
            #expect(quick.state.runs.last?.status == .completed)
            #expect(canvas.runs.last?.status == .completed)
        }
        let graphID = try #require(canvas.graph?.id)
        try await quick.prepareForTermination(); try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = QuickGenerationController(store: reopened) { services(for: reopened) }
        await restored.load()
        #expect(restored.draft?.node.parameters["loadingStrategy"] == .text("ssdLayered"))
        let restoredCanvas = WorkflowController(services: services(for: reopened)); await restoredCanvas.load()
        #expect(restoredCanvas.graphs.first { $0.id == graphID }?.nodes.first?.parameters["loadingStrategy"] == .text("ssdLayered"))
        #expect(await engine.requests.count == 4) // Reload does not submit another request.
        try await restored.prepareForTermination(); try await restoredCanvas.close(); try await reopened.close()
    }

    @Test func r5ReopenAndExportApprovedTextToAnotherFolderWithoutInference() async throws {
        let (root, store, engine, c) = try await fixture()
        let a = root.appendingPathComponent("A/Output"), b = root.appendingPathComponent("B/Output")
        for url in [a, b] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        c.setDestination(a)
        c.addExample("text")
        let review = try #require(c.graph?.nodes.last?.id)
        c.addNode(operationID: "d.asset.export")
        let target = try #require(c.selectedNodeID)
        c.connect(source: review, sourcePort: "output", target: target, targetPort: "input")
        await c.run(target: target, only: false)
        let waiting = try #require(c.runs.last)
        let step = try #require(waiting.steps.last)
        try #require(step.node.id == review && step.status == .waiting)
        let approved = "Approved S10"
        await c.decide(stepID: step.id, accept: true, text: approved, candidateID: nil, acceptPartial: false)
        await c.resume(runID: waiting.id)
        let first = try #require(c.runs.last?.steps.last)
        try #require(c.runs.last?.status == .completed && first.node.id == target)
        try #require(await engine.requests.count == 1)
        try await c.close(); try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let other = WorkflowController(services: WorkflowServices(store: reopened, session: session,
            defaultIdentity: { $0 == .text ? "text:fixture" : "image:fixture" }) { _, _ in
                throw DIssue("Export-only run must not acquire a model")
            })
        await other.load(); other.setDestination(b)
        await other.run(target: target, only: true)
        let second = try #require(other.runs.last?.steps.last)
        try #require(other.runs.last?.status == .completed && second.id != first.id)
        #expect(second.inputs == first.inputs)
        for (directory, call) in [(a, first), (b, second)] {
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            try #require(entries.count == 1)
            let receipt = try JSONDecoder().decode(WorkflowExportReceipt.self,
                from: Data(contentsOf: entries[0].appendingPathComponent("receipt.json")))
            #expect(receipt.id == call.id && call.outputs["output"] == .receipt(receipt))
            #expect(try Data(contentsOf: entries[0].appendingPathComponent("1.txt")) == Data(approved.utf8))
        }
        #expect(await engine.requests.count == 1)
        try await other.close(); try await reopened.close()
    }

    @Test func textWaitReopensIdempotentDecisionAndNoSilentRun() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let graph = try #require(c.graph); let target = try #require(graph.nodes.last?.id)
        await c.run(target: target, only: false)
        #expect(c.errorMessage == nil); #expect(c.runs.last?.status == .waiting)
        #expect(await engine.requests.count == 1)
        let step = try #require(c.runs.last?.steps.last)
        let before = await store.snapshot(); #expect(before.draft.prompt == "")
        await c.decide(stepID: step.id, accept: true, text: "人工确认 🇯🇵 e\u{301}", candidateID: nil, acceptPartial: false)
        #expect(c.errorMessage == nil)
        let assets = await store.snapshot().assets.count
        await c.decide(stepID: step.id, accept: true, text: "不同重复请求", candidateID: nil, acceptPartial: false)
        #expect(await store.snapshot().assets.count == assets)
        #expect(await engine.requests.count == 1)
        await c.resume(runID: try #require(c.runs.last?.id)); #expect(c.runs.last?.status == .completed)
        let archive = try #require(try await store.workflowState().archive)
        #expect(archive.runs.last?.steps.last?.decision?.accepted == true)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = try #require(try await reopened.workflowState().archive)
        #expect(restored.runs == archive.runs); #expect(restored.graphs == archive.graphs)
        try await reopened.close()
    }

    @Test func pendingWaitSurvivesCloseAndStaleConfirmationCannotPublish() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("template"); let g = try #require(c.graph)
        await c.run(target: try #require(g.nodes.last?.id), only: false)
        let waiting = try #require(c.runs.last?.steps.last)
        #expect(waiting.status == .waiting)
        let original = try #require(try await store.workflowState().archive)
        c.setParameter(nodeID: g.nodes[0].id, key: "text", value: .text("new original"))
        await c.decide(stepID: waiting.id, accept: true, text: "stale", candidateID: nil, acceptPartial: false)
        #expect(c.errorMessage?.contains("过期") == true)
        #expect(try await store.workflowState().archive?.assets == original.assets)
        c.undo(); c.errorMessage = nil
        await c.save(); try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive?.runs.last?.status == .waiting)
        try await reopened.close()
    }

    @Test func unacceptedReviewDraftSurvivesReopenAndNeverPublishesOrRuns() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("template"); let target = try #require(c.graph?.nodes.last?.id)
        await c.run(target: target, only: false)
        let run = try #require(c.runs.last); let step = try #require(run.steps.last)
        let original = await store.snapshot().assets
        let draft = "未接受 👩🏽‍🎨 e\u{301}"
        c.editReviewText(stepID: step.id, text: draft)
        #expect(c.runs.last?.steps.last?.decision == nil)
        #expect(await store.snapshot().assets == original)
        #expect(await engine.requests.isEmpty)
        c.addExample("text")
        c.editReviewText(stepID: step.id, text: "wrong selected graph")
        #expect(c.runs.last?.steps.last?.reviewTextDraft == draft)
        await c.save(); try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = try #require(try await reopened.workflowState().archive)
        #expect(restored.runs.last?.steps.last?.reviewTextDraft == draft)
        #expect(restored.runs.last?.status == .waiting)
        #expect(restored.runs.last?.steps.last?.decision == nil)
        #expect(await reopened.snapshot().assets == original)
        c.editReviewText(stepID: step.id, text: "late callback")
        #expect(c.runs.last?.steps.last?.reviewTextDraft == draft)
        try await reopened.close()
    }

    @Test func sameModelSelectionSurvivesReopenThenSwitchesAndFollowsNewDefault() async throws {
        let (root, store, engine, c) = try await fixture()
        c.addExample("text")
        let node = try #require(c.graph?.nodes[1])
        let target = try #require(c.modelSelectionTarget(nodeID: node.id))
        let automatic = try #require(c.modelSelection(for: node))
        #expect(automatic.isAutomatic && automatic.identity == "text:fixture")
        let stale = WorkflowModelResolution(identity: automatic.identity, installation: ModelID(),
            source: automatic.source, blocker: nil)
        #expect(throws: DIssue.self) { _ = try c.validateAutomaticModel(stale, for: target) }
        #expect(c.graph?.nodes[1] == node && c.isCurrent(target))
        c.bindModel(try c.validateAutomaticModel(automatic, for: target), to: target)
        let manual = try #require(c.graph?.nodes[1])
        #expect(c.modelSelection(for: manual)?.source == .manual)
        #expect(manual.selectedFromDefault == true)
        c.undo()
        #expect(c.graph?.nodes[1] == node)
        #expect(!c.isCurrent(target))
        c.redo()
        let beforeClose = try #require(c.modelSelectionTarget(nodeID: node.id))
        try await c.saveExplicitEdits()
        try await c.close(); try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let services = WorkflowServices(store: reopened, session: session, operationSelection: { _, manual in
            .resolve(manual: manual, project: "text:new", quick: nil,
                compatible: ["text:new", "text:other"], installations: [:], selected: [:],
                unavailable: [], verifiedLegacy: ["text:new", "text:other"])
        }, resolveModel: { _, id in
            .init(identity: id, reference: .init(directory: root, revision: String(id.dropFirst(5))), backendID: "fixture.text")
        })
        let other = WorkflowController(services: services)
        await other.load()
        let stored = try #require(other.graph?.nodes[1])
        #expect(!other.isCurrent(beforeClose))
        #expect(stored == manual)
        let withdrawn = try #require(other.modelSelection(for: stored))
        #expect(withdrawn.source == .manual && withdrawn.identity == "text:fixture")
        #expect(withdrawn.blocker == .unsupported && !withdrawn.isAutomatic)
        let slice = try WorkflowScopePlanner.select(graph: #require(other.graph), selection: .through(node.id),
                                                    tools: other.tools, registry: other.registry)
        let issue = await other.previewIssue(in: slice, allowReuse: false)
        #expect(issue?.nodeID == node.id && issue?.code == withdrawn.blockerCode)
        await other.run(target: node.id, only: false)
        let failed = try #require(other.runs.last)
        #expect(failed.status == .failed && failed.graph.nodes[1] == stored)
        #expect(await engine.requests.isEmpty)
        let replace = try #require(other.modelSelectionTarget(nodeID: node.id))
        try replace.validateSelection("text:other")
        other.bindModel("text:other", to: replace)
        other.followDefault(replace)
        #expect(other.graph?.nodes[1].parameters["modelID"] == .text("text:other"))
        let restore = try #require(other.modelSelectionTarget(nodeID: node.id))
        other.followDefault(restore)
        let restored = try #require(other.graph?.nodes[1])
        #expect(restored == node)
        let plan = try WorkflowPlanCompiler().compile(#require(other.graph))
        let selection = try #require(other.modelSelections(in: plan).first?.resolution)
        #expect(selection.identity == "text:new" && selection.isAutomatic)
        await other.run(target: node.id, only: false)
        #expect(await engine.requests.last?.model.revision == "new")
        #expect(other.runs.last?.graph.nodes[1].parameters["modelID"] == .text("text:new"))
        #expect(other.graph?.nodes[1] == node)
        #expect(other.runs.first == failed)
        try await other.close(); try await reopened.close()
    }

    @Test func projectReopenResolvesEarlierTextModelAfterAnotherDefaultWasRegistered() async throws {
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("model-reopen-" + UUID().uuidString)
        let a = base.appendingPathComponent("A"), b = base.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let suite = "D.ModelBindings." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = WorkflowFixtureEngine(directory: base)
        let factory: @Sendable (URL) async throws -> WorkbenchSession = { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
                validateTextModel: { url in .init(directory: url, revision: url.lastPathComponent) })
        }
        let project = base.appendingPathComponent("多模型.dproject")
        let owner = ProjectSession(sessionFactory: factory, settings: settings)
        await owner.createProject(at: project)
        #expect(owner.errorMessage == nil)
        await owner.registerTextModel(at: a)
        await owner.registerTextModel(at: b)
        await owner.openWorkflow()
        let first = try #require(owner.workflow)
        first.addExample("text")
        let id = try #require(first.graph?.nodes[1].id)
        first.setParameter(nodeID: id, key: "modelID", value: .text("text:A"))
        _ = await owner.requestClose(); #expect(owner.manifest == nil)
        let reopened = ProjectSession(sessionFactory: factory, settings: settings)
        await reopened.openProject(at: project); await reopened.openWorkflow()
        let c = try #require(reopened.workflow)
        c.selectedGraphID = c.graphs.first?.id
        await c.run(target: id, only: false)
        #expect(c.errorMessage == nil)
        #expect(await engine.requests.last?.model.revision == "A")
        #expect(c.modelChoices.contains { $0.id == "text:A" })
        #expect(c.modelChoices.contains { $0.id == "text:B" })
        _ = await reopened.requestClose(); #expect(reopened.manifest == nil)
    }

    @Test func explicitReplacementCopySurvivesRefreshOfOldDefault() async throws {
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("model-copy-" + UUID().uuidString)
        let a = base.appendingPathComponent("old-copy"), b = base.appendingPathComponent("new-copy")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let suite = "D.ModelCopy." + UUID().uuidString, settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = WorkflowFixtureEngine(directory: base)
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "text",
                validateTextModel: { url in .init(directory: url, revision: "same") })
        }, settings: settings)
        await owner.createProject(at: base.appendingPathComponent("test.dproject"))
        await owner.registerTextModel(at: a); await owner.openWorkflow()
        let c = try #require(owner.workflow); c.addExample("text"); c.selectedNodeID = c.graph?.nodes[1].id
        let target = try #require(c.modelSelectionTarget())
        await owner.registerWorkflowModel(at: b, target: target, controller: c)
        owner.refreshWorkflowModels()
        await c.run(target: target.nodeID, only: false)
        #expect(c.errorMessage == nil)
        let actual = try #require(await engine.requests.last?.model.directory)
        print("BOUNDARY_RELOCATED_MODEL=\(actual.absoluteString), expected=\(b.absoluteString)")
        #expect(actual.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path)
        #expect(actual.resolvingSymlinksInPath().path != a.resolvingSymlinksInPath().path)
        _ = await owner.requestClose()
    }

    @Test func publicationAndRunningCopyShareAdmissionWithoutReleasingExternalBusy() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let original = try #require(c.graph)
        let compute = WorkflowSubmitGate(); await engine.suspend(using: compute)
        let execution = Task { await c.run(target: original.nodes[1].id, only: false) }
        try await waitForRepairGate(compute)
        let protected = try #require(c.rootGraph)
        let publication = WorkflowSubmitGate(); c.afterTextPublication = { await publication.wait() }
        let request = Task { await c.publishText("joint", origin: "fixture") }
        try await waitForRepairGate(publication)
        await publication.open(); await request.value
        let copy = try #require(c.graph), ref = try #require(copy.nodes.last?.assetReference)
        #expect(copy.id != protected.id && copy.nodes.count == protected.nodes.count + 1)
        #expect(c.graphs.first { $0.id == protected.id } == protected)
        #expect(try await store.workflowText(ref) == "joint")
        // An old target must not redirect into the already existing copy, even
        // with no external busy condition to mask an identity bug.
        c.selectedGraphID = protected.id
        let before = c.graphs
        await c.publishText("old target", origin: "fixture")
        #expect(c.graphs == before && c.errorMessage != nil)
        #expect(!c.externalOperationBusy())
        // A request from the copy is invalidated solely by switching selection.
        c.selectedGraphID = copy.id
        let later = WorkflowSubmitGate(); c.afterTextPublication = { await later.wait() }
        let old = Task { await c.publishText("changed selection", origin: "fixture") }
        try await waitForRepairGate(later)
        c.selectedGraphID = protected.id
        await later.open(); await old.value
        #expect(c.graphs == before && c.errorMessage?.contains("已保存") == true)
        #expect(!c.externalOperationBusy())
        await compute.open(); await execution.value
        try await c.close(); try await store.close()
    }

    @Test(arguments: ["map", "loop", "branch"])
    func runningEditingCopyAllowsBodyNavigationWithoutChangingOriginal(kind: String) async throws {
        let (_, store, engine, c) = try await fixture()
        var original = WorkflowExamples.text()
        let data = try WorkflowLanguageExamples.make(.data)
        let control = try #require(data.graph.nodes.first { $0.operationID == "d.control." + kind })
        original.nodes.append(control)
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [original], runs: [], expectedRevision: revision)
        await c.load()
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        let execution = Task { await c.run(target: original.nodes[1].id, only: false) }
        do {
            try await waitForRepairGate(gate)
            let protected = try #require(c.rootGraph), frozen = try #require(c.runs.last)
            let slot = kind == "branch" ? "then" : "body"
            c.moveNodes([.init(nodeID: control.id, x: 300, y: 700)], target: try #require(c.canvasInsertionTarget()))
            let copy = try #require(c.rootGraph)
            try #require(copy.id != protected.id && c.canEditCanvas)
            let graphs = c.graphs, canUndo = c.canUndo
            c.openBody(nodeID: control.id, slot: slot)
            #expect(c.bodyPath == [.init(nodeID: control.id, slot: slot)])
            #expect(c.graphs == graphs && c.canUndo == canUndo)
            c.closeBody()
            #expect(c.bodyPath.isEmpty && c.selectedNodeID == control.id)
            #expect(c.graphs == graphs && c.canUndo == canUndo)
            #expect(c.runs.last?.graph == frozen.graph && c.runs.last?.planCheckpoint == frozen.planCheckpoint)
            #expect(c.graphs.first { $0.id == protected.id } == protected)
            // A callback after an external owner or close acquired the surface cannot navigate.
            c.externalOperationBusy = { true }
            c.openBody(nodeID: control.id, slot: slot); #expect(c.bodyPath.isEmpty)
            c.externalOperationBusy = { false }
            await gate.open(); await execution.value
            try await c.prepareForClose()
            c.openBody(nodeID: control.id, slot: slot); #expect(c.bodyPath.isEmpty)
            c.cancelClosing(); c.openBody(nodeID: control.id, slot: slot)
            let beforeClosing = c.bodyPath
            try await c.prepareForClose(); c.closeBody()
            #expect(c.bodyPath == beforeClosing && c.graphs == graphs)
            c.cancelClosing(); c.closeBody()
            try await c.close()
            c.openBody(nodeID: control.id, slot: slot); #expect(c.bodyPath.isEmpty)
        } catch { await gate.open(); await execution.value; try? await c.close(); try? await store.close(); throw error }
        try await store.close()
    }

    @Test(arguments: ["map", "loop", "branch"])
    func bodyNavigationOnRunningOriginalDefersCopyUntilActualEdit(kind: String) async throws {
        let (_, store, engine, c) = try await fixture()
        var original = WorkflowExamples.text()
        let data = try WorkflowLanguageExamples.make(.data)
        let control = try #require(data.graph.nodes.first { $0.operationID == "d.control." + kind })
        original.nodes.append(control)
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [original], runs: [], expectedRevision: revision)
        await c.load()
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        let execution = Task { await c.run(target: original.nodes[1].id, only: false) }
        do {
            try await waitForRepairGate(gate)
            let protected = try #require(c.rootGraph), graphs = c.graphs, undo = c.canUndo
            for slot in kind == "branch" ? ["then", "otherwise"] : ["body"] {
                c.openBody(nodeID: control.id, slot: slot)
                try #require(c.bodyPath == [.init(nodeID: control.id, slot: slot)])
                #expect(c.graphs == graphs && c.canUndo == undo)
                c.closeBody(); #expect(c.bodyPath.isEmpty)
            }
            let slot = kind == "branch" ? "otherwise" : "body"
            c.openBody(nodeID: control.id, slot: slot)
            let inner = try #require(c.graph?.nodes.first)
            c.moveNodes([.init(nodeID: inner.id, x: 43, y: 87)], target: try #require(c.canvasInsertionTarget()))
            #expect(c.rootGraph?.id != protected.id && c.graphs.count == graphs.count + 1)
            #expect(c.bodyPath == [.init(nodeID: control.id, slot: slot)])
            #expect(c.graphs.first { $0.id == protected.id } == protected)
            c.externalOperationBusy = { true }; c.closeBody()
            #expect(!c.bodyPath.isEmpty)
            c.externalOperationBusy = { false }; c.closeBody(); #expect(c.bodyPath.isEmpty)
            await gate.open(); await execution.value
        } catch { await gate.open(); await execution.value; try? await c.close(); try? await store.close(); throw error }
        try await c.close(); try await store.close()
    }

    @Test func r53CrossProjectRecipeHonorsCollectionAndSaveRetry() async throws {
        let f = try await imageRepairFixture(count: 1, installed: true)
        let selected = ModelID(), executable = UUID()
        f.probe.selected = selected; f.probe.executable = executable
        let q = QuickGenerationController(store: f.destination) { f.controller.services }
        await q.load()
        q.select(operationID: "d.image.generate", modelID: WorkflowLifecycleTests.installedImageIdentity)
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("Moon garden"), draftID: id)
        q.start(); await q.waitForCompletion(); try await q.flush()
        let run = try #require(q.state.runs.last)
        let ref = try #require(run.candidates.first?.asset)
        let spec = try #require(DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" })
        let work = WorkbenchSession(engine: f.engine, backendID: spec.engine.id,
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, imageCapability: .scalableKlein4B)
        let service = WorkflowServices(store: f.source, session: work, installationBookmark: { _ in selected }) { _, identity in
            .init(identity: identity, reference: .init(directory: f.root, revision: spec.executionRevision, installationID: executable),
                  backendID: spec.engine.id, installationID: selected, imageRecipe: .klein(capability: .scalableKlein4B))
        }
        let c = WorkflowController(services: service)
        await c.load(); await c.initializeAssetCollection()
        let src = await f.destination.snapshot(), dest = await f.source.snapshot()
        let request = WorkflowController.CollectionTarget(instanceID: dest.effectiveInstanceID, name: dest.name,
            sourceInstanceID: src.effectiveInstanceID, source: ref, sourceRunID: run.id)
        let receipt = await c.collectResult(request, from: f.destination, isCurrent: { true })
        guard case .saved(_, let copy, _) = receipt else { Issue.record("Cross-project save failed"); return }
        let target = try #require(c.canvasInsertionTarget())
        await #expect(throws: QuickRecipeFailure.notCollected) {
            try await c.collectedQuickWorkflow(for: ref, from: f.destination, target: target, isCurrent: { true })
        }
        let plan = try await c.collectedQuickWorkflow(for: copy, from: f.destination, target: target, isCurrent: { true })
        #expect(plan.nodes[0].parameters["text"] == .text("Moon garden") && c.graphs.isEmpty)
        c.beforeHistorySave = { throw DIssue("Controlled recipe save failure") }
        await #expect(throws: (any Error).self) {
            try await c.addCollectedQuickWorkflow(for: copy, from: f.destination, target: target, isCurrent: { true })
        }
        let graph = try #require(c.graph)
        c.beforeHistorySave = {}
        try await c.saveExplicitEdits()
        #expect(try await f.source.workflowState().archive?.graphs == [graph])
        let owner = try #require(c.assetLibraryOwner)
        try await c.setCollected([.asset(copy)], collected: false, owner: owner)
        let next = try #require(c.canvasInsertionTarget())
        await #expect(throws: QuickRecipeFailure.notCollected) {
            try await c.collectedQuickWorkflow(for: copy, from: f.destination, target: next, isCurrent: { true })
        }
        #expect(c.graphs.count == 1 && !c.isCollected(.asset(copy)))
        #expect(await f.engine.requests.count == 1)
        try await c.close(); try await f.controller.close()
        try await f.destination.close(); try await f.source.close()
    }

    @Test func containerDropConnectsOneEditAndRejectsOccupiedOrStaleTargets() async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture()
        let record = try #require(c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)])).calls.first)
        let source = WorkflowLibrarySource.runtime(try .capture(record, port: "preview"))
        let node = try #require(c.registry.operation("d.text.confirm")).definition.makeNode()
        let archive = try #require(try await store.workflowState().archive)
        let graph = WorkflowGraph(nodes: [node])
        _ = try await store.saveWorkflow(graphs: archive.graphs + [graph], runs: archive.runs, expectedRevision: archive.revision)
        await c.load(); c.selectedGraphID = graph.id
        let owner = try #require(c.assetLibraryOwner), target = try #require(c.canvasInsertionTarget())
        try await c.insertLibrarySources([source], owner: owner, target: target, x: 100, y: 100, inputNode: node.id, inputPort: "input")
        #expect(c.graph?.nodes.count == 2 && c.graph?.connections.count == 1)
        let after = c.graphs, occupied = try #require(c.canvasInsertionTarget())
        await #expect(throws: (any Error).self) { try await c.insertLibrarySources([source], owner: owner, target: occupied, x: 100, y: 100, inputNode: node.id, inputPort: "input") }
        await #expect(throws: (any Error).self) { try await c.insertLibrarySources([source], owner: owner, target: target, x: 100, y: 100) }
        #expect(c.graphs == after)
        c.undo(); #expect(c.graph?.nodes == [node] && c.graph?.connections.isEmpty == true)
        c.redo(); #expect(c.graphs == after)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
}
