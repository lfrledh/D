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
    @Test func sameIdentityInstallationNeverUnlocksRecipe() async throws {
        let (_, store, _, c) = try await fixture()
        let route = try #require(DeclaredModel.routes.first {
            $0.kind == .music && $0.model.offered
        })
        c.addBlankGraph()
        c.addNode(operationID: route.id)
        let t = try #require(c.modelSelectionTarget())
        let before = c.graph
        #expect(!t.canChangeModel)
        #expect(c.canChooseInstallation(t))
        try t.validateSelection(route.identity)
        #expect(throws: DIssue.self) { try t.validateSelection(route.identity + "-wrong") }
        c.bindModel(route.identity, to: t)
        #expect(c.graph == before)
        let id = UUID()
        let pin = QuickRecipeInstallation(identity: route.identity, selected: id,
            executable: id, revision: route.model.executionRevision)
        _ = c.edit { graph in graph.nodes[0].recipeInstallation = pin }
        let locked = try #require(c.modelSelectionTarget(nodeID: t.nodeID))
        #expect(!c.canChooseInstallation(t))
        #expect(!c.canChooseInstallation(locked))
        #expect(c.graph?.nodes.first?.recipeInstallation == pin)
        try await c.close()
        try await store.close()
    }

    @Test func r5DevPreflightBeforeInstallationLookup() async throws {
        try await checkImageSupply(operation: WorkflowModelRoutes.fluxDev, modelRevision: FluxDevRegistration.revision,
                                   offered: FluxDevRegistration.offered)
    }

    @Test func cardDeletionUsesIdentityAndScopeAndIsOneUndo() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text")
        let inputID = try #require(c.graph?.nodes.first?.id)
        await c.run(target: inputID, only: false)
        try #require(c.errorMessage == nil && !c.runs.isEmpty && !c.availableAssets.isEmpty)
        let graph = try #require(c.graph)
        let first = try #require(graph.nodes.first)
        let other = try #require(graph.nodes.last)
        c.selectedNodeID = other.id
        c.selectedNodeIDs = [first.id, other.id]
        let target = try #require(c.canvasInsertionTarget())
        let assets = c.availableAssets, runs = c.runs
        #expect(c.deleteNode(id: first.id, target: target))
        #expect(c.selectedNodeID == other.id && c.selectedNodeIDs == [other.id])
        #expect(c.graph?.nodes.contains { $0.id == first.id } == false)
        #expect(c.graph?.connections.contains { $0.sourceNode == first.id || $0.targetNode == first.id } == false)
        #expect(c.graph?.layout.contains { $0.nodeID == first.id } == false)
        #expect(c.availableAssets == assets && c.runs == runs)
        c.undo()
        #expect(c.graph == graph)
        c.externalOperationBusy = { true }
        #expect(!c.deleteNode(id: first.id, target: target))
        #expect(c.graph == graph && c.selectedNodeID == other.id)
        c.externalOperationBusy = { false }
        c.setParameter(nodeID: first.id, key: "text", value: .text("changed"))
        let changed = c.graph
        #expect(!c.deleteNode(id: first.id, target: target))
        #expect(c.graph == changed)
        let fresh = try #require(c.canvasInsertionTarget())
        #expect(!c.deleteNode(id: UUID(), target: fresh))
        #expect(c.graph == changed)
        #expect(c.deleteNode(id: first.id, target: fresh))
        try await c.saveExplicitEdits()
        let archive = try #require(try await store.workflowState().archive)
        #expect(archive.graphs == c.graphs)
        #expect(archive.runs == runs)
    }

    @Test func switchingProjectsWaitsForAdmittedGraphAndNeverWritesIntoNewProject() async throws {
        let (root, unused, engine, _) = try await fixture(); try await unused.close()
        let suite = "D.M0.Switch." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let subject = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
                validateTextModel: { .init(directory: $0, revision: "fixture") })
        }, settings: settings, closeDecision: { .wait })
        let bURL = root.appendingPathComponent("B.dproject")
        let b = try await ProjectStore.create(at: bURL, name: "B"); let bID = await b.snapshot().id; try await b.close()
        let aURL = root.appendingPathComponent("A.dproject")
        await subject.createProject(at: aURL); await subject.registerTextModel(at: root); await subject.openWorkflow()
        let c = try #require(subject.workflow); c.addExample("text"); let graph = try #require(c.graph)
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        let run = Task { await c.run(target: graph.nodes[1].id, only: false) }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await !engine.requests.isEmpty }
        #expect(await engine.requests.count == 1)
        c.setParameter(nodeID: graph.nodes[0].id, key: "text", value: .text("A edited after submission"))
        let copy = try #require(c.graph)
        #expect(copy.id != graph.id)
        let switchProject = Task { await subject.openProject(at: bURL) }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { subject.isChangingProject }
        #expect(subject.manifest?.id != bID && subject.isChangingProject)
        await gate.open(); await run.value; await switchProject.value
        #expect(subject.manifest?.id == bID)
        #expect(subject.manifest?.assets.isEmpty == true)
        // B2 creates the empty asset-library metadata on activation. A snapshot
        // pointer is valid; no graph, run or output from A may leak into B.
        let bStore = try #require(subject.currentStore)
        let bArchive = try #require(try await bStore.workflowState().archive)
        #expect(bArchive.graphs.isEmpty && bArchive.runs.isEmpty && bArchive.assets.isEmpty)
        let old = try await ProjectStore.open(at: aURL)
        let history = try #require(try await old.workflowState().archive)
        #expect(history.runs.last?.status == .completed)
        #expect(history.runs.last?.graph.nodes[0].parameters["text"] == graph.nodes[0].parameters["text"])
        #expect(history.graphs.first { $0.id == graph.id }?.nodes[0].parameters["text"] == graph.nodes[0].parameters["text"])
        #expect(history.graphs.first { $0.id == copy.id }?.nodes[0].parameters["text"] == .text("A edited after submission"))
        #expect(history.assets.allSatisfy { $0.reference.projectID != bID })
        try await old.close(); #expect(await subject.requestClose())
    }

    @Test func fullGraphPartialRetryAndSelectionAreExplicit() async throws {
        let (_, store, engine, c) = try await fixture()
        await engine.failSecond(); c.addExample("image")
        let g = try #require(c.graph); let target = try #require(g.nodes.last?.id)
        await c.run(target: target, only: false)
        #expect(c.runs.last?.status == .waiting)
        #expect(await engine.requests.count == 1) // no image before text confirmation
        let confirm = try #require(c.runs.last?.steps.last(where: { $0.status == .waiting }))
        await c.decide(stepID: confirm.id, accept: true, text: "A quiet garden", candidateID: nil, acceptPartial: false)
        #expect(await engine.requests.count == 1)
        await c.resume(runID: try #require(c.runs.last?.id))
        #expect(c.errorMessage == nil)
        let generation = try #require(c.runs.last?.steps.first(where: { $0.node.operationID == "d.image.generate" }))
        #expect(generation.status == .partial)
        let candidates = try #require(generation.outputs["output"]?.candidates)
        #expect(candidates.filter { $0.asset != nil }.count == 2)
        let choose = try #require(c.runs.last?.steps.first(where: { $0.node.operationID == "d.asset.choose" }))
        await c.decide(stepID: choose.id, accept: true, text: nil, candidateID: candidates[0].id, acceptPartial: false)
        #expect(c.errorMessage != nil); #expect(c.runs.last?.steps.first { $0.id == choose.id }?.decision == nil)
        c.errorMessage = nil
        await c.retryFailedCandidates(stepID: generation.id)
        #expect(c.errorMessage == nil)
        let retry = try #require(c.runs.last?.steps.last?.outputs["output"]?.candidates)
        #expect(retry.allSatisfy { $0.asset != nil }); #expect(retry[0].asset == candidates[0].asset); #expect(retry[2].asset == candidates[2].asset)
        #expect(await engine.requests.count == 5) // one text, three initial images, only one retry
        try await store.close()
    }

    @Test func noModelFileFlowExportAndLayoutDoNotExecuteAgain() async throws {
        let (root, store, engine, c) = try await fixture()
        let file = root.appendingPathComponent("有 空格.png"); try workflowFixturePNG().write(to: file)
        c.addExample("file"); let g = try #require(c.graph)
        await c.importFile(file, nodeID: g.nodes[0].id)
        c.setParameter(nodeID: g.nodes[2].id, key: "format", value: .text("jpeg"))
        c.setDestination(root)
        await c.run(target: g.nodes[3].id, only: false)
        #expect(c.errorMessage == nil); #expect(c.runs.last?.status == .completed); #expect(await engine.requests.isEmpty)
        let receipt = try #require(c.runs.last?.steps.last?.outputs["output"])
        guard case .receipt(let r) = receipt else { Issue.record("expected receipt"); return }
        #expect(r.names.contains("1.jpg")); #expect(r.names.contains("recipe.json"))
        let step = try #require(c.latestStep(for: g.nodes[1].id))
        c.moveNodes([.init(nodeID: g.nodes[1].id, x: 400, y: 600)], target: try #require(c.canvasInsertionTarget())); #expect(!c.isStale(step))
        await c.run(target: g.nodes[3].id, only: false); #expect(c.errorMessage == nil); #expect(await engine.requests.isEmpty)
        // Import was a copy. Mutating source cannot rewrite the authoritative imported asset.
        try Data("not a png anymore".utf8).write(to: file)
        let ref = try #require(c.graph?.nodes.first?.assetReference)
        #expect(try await store.workflowData(ref).starts(with: [137,80,78,71]))
        let record = try #require(await store.snapshot().assets.first { $0.id == ref.id })
        try Data("tampered".utf8).write(to: store.rootURL.appendingPathComponent(record.relativePath))
        await #expect(throws: (any Error).self) { _ = try await store.workflowData(ref) }
        try await store.close()
    }

    @Test func failedPublicationPreservesManifestAndRetryUsesSameAssetIdentity() async throws {
        let (_, store, _, _) = try await fixture()
        let oldBytes = try Data(contentsOf: store.rootURL.appendingPathComponent("project.json"))
        let id = UUID(), text = Data("原文".utf8)
        await #expect(throws: (any Error).self) {
            _ = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", metadata: .init(), name: "原文", parents: [],
                operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: id,
                checkpoint: { if case .beforeManifest = $0 { throw DIssue("simulated disk full") } })
        }
        #expect(try Data(contentsOf: store.rootURL.appendingPathComponent("project.json")) == oldBytes)
        #expect(await store.snapshot().assets.isEmpty)
        let result = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", name: "原文", operationID: "d.text.input", assetID: id)
        #expect(result.asset.id == id); #expect(try await store.workflowData(result.record.reference) == text)
        _ = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", name: "原文", operationID: "d.text.input", assetID: id)
        #expect(await store.snapshot().assets.count == 1); try await store.close()
    }

    @Test func saveOnlyStopsBeforeUnexecutedDownstreamAndColdResumeIsExplicit() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text")
        let original = try #require(c.graph), input = original.nodes[0], first = original.nodes[1]
        var second = try #require(c.registry.operation("d.text.rewrite")).definition.makeNode()
        second.title = "Second rewrite"
        let graph = WorkflowGraph(nodes: [input, first, second], connections: [
            .init(sourceNode: input.id, targetNode: first.id), .init(sourceNode: first.id, targetNode: second.id)])
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision)
        await c.load()
        let gate = WorkflowSaveSwitch()
        c.beforeHistorySave = {
            if gate.fails && c.runs.last?.steps.contains(where: { $0.node.id == first.id && $0.status == .completed }) == true {
                throw DIssue("save-only downstream counterexample")
            }
        }
        await c.run(target: second.id, only: false)
        let failed = try #require(c.runs.last), id = failed.id
        #expect(failed.status == .saving); #expect(await engine.requests.count == 1)
        let firstCall = try #require((c.runs.first { $0.id == id }?.planCheckpoint?.records ?? []).first { $0.step.node.id == first.id })
        gate.fails = false
        await c.retryRunSaving(runID: id)
        #expect(c.errorMessage == nil && c.runs.last?.planCheckpoint?.state == .paused)
        #expect(await engine.requests.count == 1)
        #expect(!(c.runs.first { $0.id == id }?.planCheckpoint?.records ?? []).contains { $0.step.node.id == second.id })
        #expect((c.runs.first { $0.id == id }?.planCheckpoint?.records ?? []).first { $0.step.node.id == first.id } == firstCall)
        #expect(c.runs.last?.graph == failed.graph)
        c.deactivateAfterClose()
        let reopened = WorkflowController(services: c.services); await reopened.load()
        #expect(reopened.runs.last?.planCheckpoint?.state == .paused)
        #expect(await engine.requests.count == 1)
        await reopened.resume(runID: id)
        #expect(reopened.runs.last?.status == .completed && reopened.errorMessage == nil)
        #expect(await engine.requests.count == 2)
        #expect((reopened.runs.first { $0.id == id }?.planCheckpoint?.records ?? []).first { $0.step.node.id == first.id } == firstCall)
        try await reopened.close(); try await store.close()
    }

    @Test func perNodeModelsDoNotFollowCurrentDefaultAndReleaseAfterPreparationFailure() async throws {
        let (root, store, engine, old) = try await fixture()
        defer { _ = old }
        let session = WorkbenchSession(engine: engine, backendID: "image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "text")
        var released: [String] = [], resolved: [String] = []
        var defaultID = "text:B"
        let services = WorkflowServices(store: store, session: session, defaultIdentity: { _ in defaultID }) { kind, id in
            #expect(kind == .text); resolved.append(id)
            guard ["text:A", "text:B"].contains(id) else { throw DIssue("missing") }
            return .init(identity: id, reference: .init(directory: root, revision: id), backendID: "fixture." + id,
                         release: { released.append(id) })
        }
        let operation = try #require(WorkflowRegistry.standard.operation("d.text.rewrite"))
        var nodes = (0..<3).map { _ in operation.definition.makeNode() }
        for i in nodes.indices { nodes[i].parameters["modelID"] = .text(i == 1 ? "text:B" : "text:A") }
        var graph = WorkflowGraph(name: "independent", nodes: nodes)
        let prepared = try await services.prepare(graph, nodes: nodes.map(\.id))
        defaultID = "text:OTHER"
        for node in prepared.nodes {
            _ = try await services.rewriteText("source", parents: [], context: .init(node: node, stepID: UUID(), inputs: [:]))
        }
        #expect(await engine.requests.map { $0.model.revision } == ["text:A", "text:B", "text:A"])
        #expect(resolved == ["text:A", "text:B", "text:A"])
        #expect(released.isEmpty)
        await services.finish(); #expect(released.count == 3)
        graph.nodes[1].parameters["modelID"] = .text("text:missing")
        do { _ = try await services.prepare(graph, nodes: nodes.map(\.id)); Issue.record("missing model accepted") } catch {}
        #expect(released.count == 4); #expect(await engine.requests.count == 3)
        await services.finish(); #expect(released.count == 4)
        try await store.close()
    }

    @Test func modelChooserTargetNeverFollowsLaterSelectionOrChangedBinding() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text"); let a = try #require(c.graph?.nodes[1])
        c.selectedNodeID = a.id; let previousRevision = try #require(c.modelSelectionTarget())
        c.addNode(operationID: "d.text.rewrite"); let b = try #require(c.selectedNode)
        c.bindModel("text:late", to: previousRevision)
        #expect(c.graph?.nodes.first { $0.id == a.id }?.parameters["modelID"] == .text(""))
        c.selectedNodeID = a.id; let target = try #require(c.modelSelectionTarget())
        c.selectedNodeID = b.id
        c.bindModel("text:A", to: target)
        #expect(c.graph?.nodes.first { $0.id == a.id }?.parameters["modelID"] == .text("text:A"))
        #expect(c.graph?.nodes.first { $0.id == b.id }?.parameters["modelID"] == .text(""))
        c.bindModel("text:LATE", to: target)
        #expect(c.graph?.nodes.first { $0.id == a.id }?.parameters["modelID"] == .text("text:A"))
        c.selectedNodeID = b.id; let other = try #require(c.modelSelectionTarget())
        if let id = c.selectedNodeID, let target = c.canvasInsertionTarget() { c.deleteNode(id: id, target: target) }; c.bindModel("text:B", to: other)
        #expect(c.graph?.nodes.contains { $0.id == b.id } == false)
        c.addExample("template"); c.bindModel("text:wrong-graph", to: target)
        #expect(c.graph?.nodes.allSatisfy { $0.parameters["modelID"] == nil } == true)
        try await c.close(); try await store.close()
    }

    @Test func modelChooserRejectsIdenticalNodeAndGraphInOtherBranch() async throws {
        let (_, store, _, c) = try await fixture()
        let model = try #require(c.registry.operation("d.model.language")).definition.makeNode()
        let result = try #require(c.registry.operation("d.value.return")).definition.makeNode()
        var body = WorkflowGraph(nodes: [model, result], connections: [.init(sourceNode: model.id, targetNode: result.id)])
        body.interface = .init(outputs: [.init(name: "result", nodeID: result.id, schema: .text)])
        var branch = try #require(c.registry.operation("d.control.branch")).definition.makeNode()
        branch.control = .branch(predicate: .init(comparison: .exists), then: body, otherwise: body)
        var flag = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        flag.dataConfiguration = .init(value: .boolean(true))
        let graph = WorkflowGraph(nodes: [flag, branch], connections: [.init(sourceNode: flag.id, targetNode: branch.id)])
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: revision)
        await c.load()
        c.openBody(nodeID: branch.id, slot: "then")
        let target = try #require(c.modelSelectionTarget(nodeID: model.id))
        c.closeBody()
        c.openBody(nodeID: branch.id, slot: "otherwise")
        #expect(c.graph?.id == target.graphID)
        #expect(!c.isCurrent(target))
        c.bindModel("text:late", to: target)
        #expect(c.rootGraph == graph)
        let current = try #require(c.modelSelectionTarget(nodeID: model.id))
        c.bindModel("text:fixture", to: current)
        let plan = try WorkflowPlanCompiler().compile(#require(c.rootGraph))
        let choices = c.modelSelections(in: plan)
        #expect(choices.map { $0.path.last?.slot } == ["then", "otherwise"])
        #expect(choices.map { $0.resolution.isAutomatic } == [true, false])
        #expect(choices.allSatisfy { $0.resolution.identity == "text:fixture" })

        // Identical IDs in sibling bodies must not cause an automatic choice to pin
        // its sibling, nor may a later default rewrite a persisted selection.
        let editing = try #require(c.rootGraph)
        let oldDefaults = ["op:d.model.language": "text:fixture"]
        let newDefaults = ["op:d.model.language": "text:new"]
        let upstream = try WorkflowScopePlanner.rebuild(graph: editing, selection: .through(flag.id),
                                                        modelDefaults: oldDefaults)
        #expect(upstream.steps.map { $0.node.id } == [flag.id])
        let oldPlan = try WorkflowScopePlanner.rebuild(graph: editing, selection: .through(branch.id),
                                                       modelDefaults: oldDefaults)
        let saved = try JSONEncoder().encode(oldPlan)
        let updated = try WorkflowScopePlanner.rebuild(graph: editing, selection: .through(branch.id),
                                                       modelDefaults: newDefaults)
        func modelIDs(_ plan: WorkflowPlan) throws -> [String] {
            let step = try #require(plan.steps.first { $0.node.id == branch.id })
            guard case .branch(_, let yes, let no) = step.kind else {
                Issue.record("Missing branch in scoped plan")
                return []
            }
            return try [yes, no].map { body in
                let node = try #require(body.steps.first { $0.node.id == model.id })
                return try #require(node.node.parameters["modelID"]?.string)
            }
        }
        let restored = try JSONDecoder().decode(WorkflowPlan.self, from: saved)
        #expect(try modelIDs(plan) == ["", "text:fixture"])
        #expect(try modelIDs(updated) == ["text:new", "text:fixture"])
        #expect(try modelIDs(restored) == ["text:fixture", "text:fixture"])
        #expect(c.rootGraph == editing)
        try await c.close(); try await store.close()
    }

    @Test func modelBookmarksKeepBothAndCorruptionDoesNotOverwriteOriginal() throws {
        let name = "D.boundary." + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let book = WorkflowModelBookmarks(settings: defaults)
        try book.remember(identity: "text:A", kind: .text, name: "甲", bookmark: Data([1]))
        try book.remember(identity: "text:B", kind: .text, name: "乙", bookmark: Data([2]))
        let reopened = WorkflowModelBookmarks(settings: defaults)
        #expect(try reopened.entries().map(\.identity) == ["text:A", "text:B"])
        defaults.set("corrupt", forKey: WorkflowModelBookmarks.key)
        #expect(throws: (any Error).self) { try reopened.remember(identity: "text:C", kind: .text, name: "丙", bookmark: Data([3])) }
        #expect(defaults.string(forKey: WorkflowModelBookmarks.key) == "corrupt")
    }

    @Test func referencePreflightRunsBeforeAnyModelResolutionAndAutoFitPersistsDetails() async throws {
        let (root, store, engine, controller) = try await fixture()
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, imageCapability: .scalableKlein4B)
        var resolutions = 0, releases = 0
        let service = WorkflowServices(store: store, session: session) { _, identity in
            resolutions += 1
            return .init(identity: identity, reference: .init(directory: root), backendID: "fixture.image",
                         imageRecipe: .klein(capability: .scalableKlein4B), release: { releases += 1 })
        }
        let jpeg = JPEGReferenceFixture.neutral(width: 320, height: 320)
        // The filename has the wrong suffix on purpose. Import identifies the
        // bytes and records JPEG, and preparation honors that recorded format.
        let source = root.appendingPathComponent("reference.png")
        try jpeg.write(to: source)
        let reference = try await store.importWorkflowFile(at: source)
        #expect(reference.asset.mediaType == "image/jpeg")
        let png = try PNGFixture.png(colorChunks: [])
        let other = try await store.publishWorkflowAsset(data: png, mediaType: "image/png",
            metadata: .init(width: 256, height: 256), name: "unprofiled", operationID: "d.asset.import")
        func ordered(_ references: [WorkflowAssetReference]) -> [String: WorkflowValue] {
            ["ref": .data(.list(element: .asset(.image), items: references.map { .init(value: .asset($0)) }))]
        }
        let inputs = ordered([other.record.reference, reference.record.reference])
        var node = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        node.parameters["modelID"] = .text("image:fixture")
        node.parameters["promptText"] = .text("prepare both reference images")
        node.parameters["count"] = .integer(1)
        node.parameters["referenceAutoFit"] = nil // Old recipe keeps strict mode.
        try WorkflowRegistry.standard.validate(node)

        let larger = JPEGReferenceFixture.neutral(width: 300, height: 300)
        let largerSource = root.appendingPathComponent("needs-fit.jpg")
        try larger.write(to: largerSource)
        let needsFit = try await store.importWorkflowFile(at: largerSource)
        let needsFitInputs = ordered([other.record.reference, needsFit.record.reference])
        for graphID in [nil, UUID()] as [UUID?] {
            try service.beginPlan()
            let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: needsFitInputs, graphID: graphID)
            await #expect(throws: ImageReferencePixelsError.unsupportedDimensions(300, 300, quick: graphID == nil)) {
                try await service.executeCall(context)
            }
            #expect(resolutions == 0 && releases == 0)
            #expect(await engine.requests.isEmpty)
            #expect(service.executionRecords(for: context.stepID).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: store.rootURL.appendingPathComponent("ImageInputs").path))
        }

        try service.beginPlan()
        _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: inputs, graphID: UUID()))
        node.parameters["referenceAutoFit"] = .flag(true)
        try service.beginPlan()
        let fitResult = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: needsFitInputs))
        guard case .outputs(let values) = fitResult else { Issue.record("Expected image outputs"); return }
        let fittedAsset = try #require(values["output"]?.candidates.first?.asset)
        #expect(resolutions == 2 && releases == 2)
        let submitted = await engine.requests
        #expect(submitted.count == 2)
        let last = try #require(submitted.last)
        guard let request = try last.input.frozenImage() else { Issue.record("Expected image request"); return }
        let references = try request.resolvedReferences()
        #expect(references.map(\.width) == [256, 288])
        #expect(references.map(\.height) == [256, 288])
        #expect(references.map { $0.url.lastPathComponent } == ["reference-0.rgb", "reference-1.rgb"])
        let before = try await store.assetMetadataSnapshot(id: needsFit.asset.id, reference: needsFit.record.reference)
        #expect(before.asset == needsFit.asset)
        #expect(try await store.workflowData(needsFit.record.reference) == larger)
        try await controller.close()
        try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let snapshot = try await reopened.assetMetadataSnapshot(id: fittedAsset.assetID, reference: fittedAsset)
        let details = try #require(snapshot.record?.metadata)
        #expect(details["image.reference.1.width"] == "256")
        #expect(details["image.reference.1.scaled"] == "false")
        #expect(details["image.reference.2.cropped"] == "true")
        #expect(ImageReferenceFit.adjustments(in: details) == [
            ["index": "2", "sourceWidth": "300", "sourceHeight": "300", "width": "288", "height": "288"]
        ])
        #expect(try await reopened.workflowData(needsFit.record.reference) == larger)
        try await reopened.close()
    }

    @Test func cancelledModelPreparationReleasesLateLeaseWithoutSubmitting() async throws {
        let (root, store, engine, _) = try await fixture()
        let session = WorkbenchSession(engine: engine, backendID: "image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let gate = WorkflowSubmitGate(); var released = 0
        let services = WorkflowServices(store: store, session: session) { _, id in
            await gate.wait()
            return .init(identity: id, reference: .init(directory: root), backendID: "fixture", release: { released += 1 })
        }
        var node = try #require(WorkflowRegistry.standard.operation("d.text.rewrite")).definition.makeNode()
        node.parameters["modelID"] = .text("text:A")
        let graph = WorkflowGraph(nodes: [node])
        let work = Task { try await services.prepare(graph, nodes: [node.id]) }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await gate.entered }
        #expect(await gate.entered)
        await services.cancel(); await gate.open()
        do { _ = try await work.value; Issue.record("cancelled preparation accepted") } catch is CancellationError {} catch { Issue.record("unexpected failure") }
        #expect(released == 1); #expect(await engine.requests.isEmpty)
        await services.finish(); #expect(released == 1)
        try await store.close()
    }

    @Test func wrongResolverIdentityAndMissingRecipeDoNotLeakOrFallback() async throws {
        let (root, store, engine, _) = try await fixture()
        let session = WorkbenchSession(engine: engine, backendID: "image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        var released = 0
        let services = WorkflowServices(store: store, session: session) { _, _ in
            .init(identity: "wrong", reference: .init(directory: root), backendID: "fixture", release: { released += 1 })
        }
        var node = try #require(WorkflowRegistry.standard.operation("d.text.rewrite")).definition.makeNode()
        node.parameters["modelID"] = .text("text:A")
        do { _ = try await services.prepare(.init(nodes: [node]), nodes: [node.id]); Issue.record("wrong identity accepted") } catch {}
        #expect(released == 1)
        let image = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        do { _ = try await services.prepare(.init(nodes: [image]), nodes: [image.id]); Issue.record("missing image recipe accepted") } catch {}
        #expect(released == 2); #expect(await engine.requests.isEmpty)
        try await store.close()
    }

    @Test func closeWithWaitDoesNotRejectSecondModelDuringPreparation() async throws {
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("model-wait-" + UUID().uuidString)
        let a = base.appendingPathComponent("A"), b = base.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let suite = "D.ModelWait." + UUID().uuidString, settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = WorkflowFixtureEngine(directory: base), validation = WorkflowValidationControl()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "text",
                validateTextModel: { url in await validation.validate(url) })
        }, settings: settings)
        await owner.createProject(at: base.appendingPathComponent("test.dproject"))
        await owner.registerTextModel(at: a); await owner.registerTextModel(at: b); await owner.openWorkflow()
        let c = try #require(owner.workflow); c.addExample("text")
        let first = try #require(c.graph?.nodes[1].id)
        c.setParameter(nodeID: first, key: "modelID", value: .text("text:A"))
        c.addNode(operationID: "d.text.rewrite"); let second = try #require(c.selectedNodeID)
        c.setParameter(nodeID: second, key: "modelID", value: .text("text:B"))
        c.connect(source: first, sourcePort: "output", target: second, targetPort: "input")
        await validation.arm()
        let run = Task { await c.run(target: second, only: false) }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await validation.gate.entered }
        #expect(await validation.gate.entered)
        let close = Task { await owner.requestClose(decision: .wait) }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { owner.isChangingProject }
        #expect(owner.isChangingProject)
        await validation.gate.open(); await run.value
        #expect(await close.value)
        #expect(await engine.requests.map { $0.model.revision } == ["A", "B"])
        #expect(c.errorMessage == nil)
    }




    @Test func canvasModelShortcutRejectsWrongKindAndDoesNotRun() async throws {
        let (_, store, engine, c) = try await fixture()
        c.modelChoices = [.init(id: "text:test", kind: .text, displayName: "test")]
        c.addNode(operationID: "d.image.generate", modelID: "text:test")
        #expect(c.graphs.isEmpty)
        c.addNode(operationID: "d.model.language", modelID: "text:test", x: 101, y: 120)
        let node = try #require(c.selectedNode)
        #expect(node.parameters["modelID"]?.string == "text:test")
        #expect(c.graph?.layout.first?.x == 101)
        c.undo(); #expect(c.graphs.isEmpty); c.redo()
        let savedTarget = try #require(c.canvasInsertionTarget())
        c.externalOperationBusy = { true }
        let before = c.graphs; c.addNode(operationID: "d.text.input")
        #expect(c.canvasInsertionTarget() == nil)
        c.moveNodes([.init(nodeID: node.id, x: 1, y: 2)], target: savedTarget)
        #expect(c.graphs == before)
        #expect(await engine.requests.isEmpty)
        c.externalOperationBusy = { false }; try await c.close(); try await store.close()
    }

    @Test func runningDirectoryRegistrationReportsRefusalWithoutReadingDirectory() async throws {
        let (root, unused, engine, _) = try await fixture(); try await unused.close()
        let suite = "D.A2.Directory." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let validationProbe = A2DirectoryValidationProbe()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
                validateTextModel: { url in await validationProbe.validate(url, revision: "fixture") })
        }, settings: settings)
        await owner.createProject(at: root.appendingPathComponent("directory.dproject"))
        await owner.registerTextModel(at: root); await owner.openWorkflow()
        let c = try #require(owner.workflow); c.addExample("text"); c.selectedNodeID = c.graph?.nodes[1].id
        // The fixed-identity guard applies to explicit bindings. Running the
        // example must no longer turn a following-default node into a fixed one.
        c.setParameter(nodeID: try #require(c.selectedNodeID), key: "modelID", value: .text("text:fixture"))
        let target = try #require(c.modelSelectionTarget())
        c.modelChoices.append(.init(id: "text:already-registered", kind: .text, displayName: "Registered fixture"))
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        let execution = Task { await c.run(target: target.nodeID, only: false) }
        do {
            try await waitForRepairGate(gate)
            let before = await validationProbe.count, graphs = c.graphs, choices = owner.explicitModelChoices
            c.errorMessage = nil; owner.errorMessage = nil
            let currentTarget = try #require(c.modelSelectionTarget())
            await owner.registerWorkflowModel(at: root.appendingPathComponent("not-a-model"), target: target, controller: c)
            #expect(c.errorMessage?.contains("当前任务正在运行或保存") == true, "Refusing a completed directory selection must provide visible feedback")
            #expect(await validationProbe.count == before)
            #expect(c.graphs == graphs && owner.explicitModelChoices == choices)
            // B2 fixes a model node's identity; rejected replacement is not an edit.
            c.bindModel("text:already-registered", to: currentTarget)
            #expect(c.rootGraph?.id == target.graphID && c.errorCode == "workflow.model.fixedIdentity")
            #expect(c.graphs == graphs)
            // An admitted input edit still invokes A2 and leaves the frozen run alone.
            let inputID = try #require(c.rootGraph?.nodes.first?.id)
            c.setParameter(nodeID: inputID, key: "text", value: .text("A2 allowed input edit"))
            #expect(c.rootGraph?.id != target.graphID)
            #expect(c.graphs.first { $0.id == target.graphID } == graphs.first { $0.id == target.graphID })
            await gate.open(); await execution.value
        } catch { await gate.open(); await execution.value; _ = await owner.requestClose(); throw error }
        #expect(await owner.requestClose())
    }

    @Test
    func lateRegistrationCannotRelocateAnExistingInstallation() async throws {
        let (root, unused, engine, _) = try await fixture(); try await unused.close()
        let suite = "D.R4.DirectoryLate." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let probe = A2DirectoryValidationProbe()
        let pending = root.appendingPathComponent("pending-model")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
                validateTextModel: { url in await probe.validate(url, revision: "registered") })
        }, settings: settings)
        await owner.createProject(at: root.appendingPathComponent("late.dproject"))
        await owner.registerTextModel(at: root); await owner.openWorkflow()
        let c = try #require(owner.workflow); c.addExample("text"); c.selectedNodeID = c.graph?.nodes[1].id
        let node = try #require(c.selectedNodeID)
        let target = try #require(c.modelSelectionTarget())
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        let original = try #require(try bookmarks.entries().first { $0.identity == "text:registered" })
        await probe.block(pending)
        let registration = Task { await owner.registerWorkflowModel(at: pending, target: target, controller: c) }
        try await waitForRepairGate(probe.gate)
        c.selectedNodeIDs = [node]
        if let id = c.selectedNodeID, let target = c.canvasInsertionTarget() { c.deleteNode(id: id, target: target) }
        await probe.gate.open()
        await registration.value
        let kept = try #require(try bookmarks.entries().first { $0.identity == original.identity })
        #expect(kept.bookmark == original.bookmark)
        #expect(c.errorCode == "state.failure.nodeChangedModelNotRebound")
        #expect(await owner.requestClose())
    }

    @Test(arguments: [false, true])
    func directoryRegistrationAdmissionAndLateFeedbackKeepExplicitTarget(startRun: Bool) async throws {
        let (root, unused, engine, _) = try await fixture(); try await unused.close()
        let suite = "D.A2.DirectoryLate." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let probe = A2DirectoryValidationProbe()
        let pending = root.appendingPathComponent("pending-model")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
                validateTextModel: { url in await probe.validate(url, revision: url.lastPathComponent == "pending-model" ? "pending-registered" : "registered") })
        }, settings: settings)
        await owner.createProject(at: root.appendingPathComponent("late.dproject"))
        await owner.registerTextModel(at: root); await owner.openWorkflow()
        let c = try #require(owner.workflow); c.addExample("text"); c.selectedNodeID = c.graph?.nodes[1].id
        let node = try #require(c.selectedNodeID)
        c.setParameter(nodeID: node, key: "modelID", value: .text("text:registered"))
        let target = try #require(c.modelSelectionTarget())
        try owner.checkWorkflowModelRegistration(target: target, controller: c)
        #expect(!owner.explicitModelChoices.contains { $0.id == "text:pending-registered" })
        await probe.block(pending)
        let registration = Task { await owner.registerWorkflowModel(at: pending, target: target, controller: c) }
        try await waitForRepairGate(probe.gate)
        let executionGate = WorkflowSubmitGate(); var execution: Task<Void, Never>?
        if startRun {
            await engine.suspend(using: executionGate)
            execution = Task { await c.run(target: target.nodeID, only: false) }
            try await waitForRepairGate(executionGate)
            #expect(c.isCurrent(target))
            #expect(!c.allowsSelection(target))
        } else {
            c.selectedNodeIDs = [target.nodeID]
            if let id = c.selectedNodeID, let target = c.canvasInsertionTarget() { c.deleteNode(id: id, target: target) } // A real target invalidation, not a rejected cross-model edit.
        }
        #expect(throws: DIssue.self) { try owner.checkWorkflowModelRegistration(target: target, controller: c) }
        let graphBefore = c.graph
        await probe.gate.open(); await registration.value
        #expect(c.graph == graphBefore)
        #expect(c.errorMessage?.contains("模型已登记，但节点未绑定") == true)
        if startRun { #expect(c.errorMessage?.contains("正在运行或保存") == true) }
        #expect(owner.explicitModelChoices.contains { $0.id == "text:pending-registered" })
        await executionGate.open(); await execution?.value
        #expect(await owner.requestClose())
        #expect(throws: DIssue.self) { try owner.checkWorkflowModelRegistration(target: target, controller: c) }
    }

    @Test(arguments: ["none", "restore", "ledger"], [false, true]) func batchSaveOnlyRetainsImageIdentityAndNeverRunsAnotherAttempt(failurePoint: String, cancelRemaining: Bool) async throws {
        let f = try await imageRepairFixture(count: 1); let c = f.controller
        defer { try? f.restoreDestination() }
        let graph = try #require(c.graph)
        var allocations = 0
        c.batchSeedSource = { allocations += 1; return UInt64.max }
        let stage = try await c.createBatchStage(selection: .through(f.nodeID), pins: [], repetitions: 2,
            expectedGraphID: graph.id, expectedRevision: graph.revision, seedStrategy: .automatic)
        let seeds = c.runs.map { $0.planCheckpoint?.batchSeeds }
        #expect(allocations == 1)
        await f.engine.configure(action: { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) })
        c.onChange = { if cancelRemaining && c.isRunning && c.services.hasPendingSaves { await c.cancel() } }
        await c.runBatchStage(stage)
        c.onChange = {}
        let run = try #require(c.runs.first), step = try #require(run.steps.last)
        let pending = try #require(c.services.retainedCandidates(stepID: step.id)?.first)
        #expect(c.services.hasPendingSaves && c.batchStages.first?.state == (cancelRemaining ? .cancelled : .savingBlocked))
        #expect(await f.engine.requests.count == 1)
        try f.restoreDestination(); f.probe.modelAvailable = false
        var didFailHistory = false
        c.beforeHistorySave = {
            let reachedFailurePoint = failurePoint == "restore" ||
                (failurePoint == "ledger" && c.batchStages.first?.attempts.first?.state == .completed)
            if reachedFailurePoint && !didFailHistory {
                didFailHistory = true
                throw DIssue("save-only \(failurePoint) history failure")
            }
        }
        await c.retryBatchSaving(stage)
        #expect(await f.engine.requests.count == 1 && f.probe.resolutions == 1)
        #expect(!c.services.hasPendingSaves)
        if failurePoint != "none" {
            #expect(didFailHistory && c.errorMessage != nil && c.hasPendingSaves)
            #expect(c.batchStages.first?.attempts.first?.state == .savingBlocked)
            #expect(c.batchStages.first?.state == (cancelRemaining ? .cancelled : .savingBlocked))
        }
        await c.retryBatchSaving(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let recovered = try #require(c.runs.first?.steps.last?.outputs["output"]?.candidates.first)
        #expect(recovered.id == pending.id && recovered.attemptID == pending.attemptID)
        #expect(recovered.asset != nil)
        #expect(c.runs[1].planCheckpoint?.records.isEmpty == true)
        #expect(c.batchStages.first?.attempts.map(\.state) == [.completed, cancelRemaining ? .cancelled : .queued])
        #expect(c.batchStages.first?.state == (cancelRemaining ? .cancelled : .paused))
        #expect(await f.engine.requests.count == 1 && f.probe.resolutions == 1)
        let saved = try #require(try await f.destination.workflowState().archive)
        #expect(saved.runs.first?.id == run.id)
        #expect(saved.batchStages?.first?.state == (cancelRemaining ? .cancelled : .paused))
        #expect(!c.hasPendingSaves)
        #expect(allocations == 1 && c.runs.map { $0.planCheckpoint?.batchSeeds } == seeds)
        #expect(recovered.seed == String(UInt64.max))
        try await c.close(); try await f.destination.close(); try await f.source.close()
    }

    @Test func imageControllerResumePublishesRetainedPNGWithoutModelAndColdReadsExactBytes() async throws {
        let f = try await imageRepairFixture(count: 1); let c = f.controller
        defer { try? f.restoreDestination() }
        await f.engine.configure(action: { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) })
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last); let step = try #require(run.steps.last)
        let pending = try #require(c.services.retainedCandidates(stepID: step.id)?.first)
        let bytes = try f.backendPNG(attemptID: pending.attemptID)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(c.services.hasPendingSaves && c.hasPendingSaves)
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(await f.engine.requests.count == 1)
        do { try await c.prepareForClose(); Issue.record("Pending image must block close") } catch {}
        // A repeated unavailable destination remains recoverable without inference.
        await c.resume(runID: run.id)
        #expect(c.services.hasPendingSaves && f.probe.resolutions == 1)
        try f.restoreDestination(); await f.engine.configure(); f.probe.modelAvailable = false
        // Stop at the real candidate/history handoff before pending publication.
        let history = c.services.candidatesChanged
        c.services.candidatesChanged = { stepID, items in
            try await history(stepID, items)
            if f.probe.failSaveOnProgress {
                f.probe.failSaveOnProgress = false
                try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved)
            }
            if f.probe.cancelOnProgress { f.probe.cancelOnProgress = false; await c.cancel() }
        }
        f.probe.failSaveOnProgress = true
        await c.resume(runID: run.id)
        #expect(c.services.hasPendingSaves && f.probe.resolutions == 1)
        #expect(c.services.retainedCandidates(stepID: step.id)?.first?.attemptID == pending.attemptID)
        try f.restoreDestination()
        f.probe.cancelOnProgress = true
        await c.resume(runID: run.id)
        #expect(c.services.hasPendingSaves && f.probe.resolutions == 1)
        #expect(await f.destination.snapshot().assets.isEmpty)
        await c.resume(runID: run.id)
        #expect(c.errorMessage == nil && c.runs.last?.status == .completed)
        let saved = try #require(c.presentationStep(nodeID: f.nodeID, runID: run.id)?.outputs["output"]?.candidates.first)
        let ref = try #require(saved.asset)
        #expect(saved.id == pending.id && saved.attemptID == pending.attemptID)
        #expect(ref.sha256 == hash && ref.projectID == c.projectID)
        #expect(try await f.destination.workflowData(ref) == bytes)
        #expect(!c.hasPendingSaves && !c.services.hasPendingSaves)
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        await c.resume(runID: run.id)
        #expect(await f.engine.requests.count == 1)
        #expect(await f.destination.snapshot().assets.count == 1)
        #expect(await f.source.snapshot().assets.isEmpty)
        try await c.close(); try await f.destination.close()
        // Cold read proves durable bytes, not recovery of in-memory pending across processes.
        let reopened = try await ProjectStore.open(at: f.destination.rootURL)
        #expect(try await reopened.workflowData(ref) == bytes)
        #expect(try await reopened.workflowState().archive?.runs.last?.steps.last?.outputs["output"]?.candidates.first?.asset == ref)
        let coldAsset = try #require(await reopened.snapshot().assets.first { $0.id == ref.assetID })
        let coldRecord = try #require(try await reopened.workflowState().archive?.assets.first { $0.reference == ref })
        let frozenRequest = try #require(await f.engine.requests.first)
        #expect(coldRecord.request == frozenRequest && coldRecord.stepID == saved.attemptID)
        #expect(frozenRequest.id == saved.attemptID && coldRecord.operationID == step.node.operationID)
        #expect(coldRecord.parents == step.inputs.values.flatMap { $0.datum?.assetReferences ?? [] })
        guard let imageRequest = try frozenRequest.input.frozenImage() else { throw DIssue("Expected frozen image request") }
        #expect(imageRequest.prompt == step.node.parameters["promptText"]?.string)
        #expect(imageRequest.seed == UInt64(pending.seed))
        #expect(imageRequest.width == step.node.parameters["width"]?.integer && imageRequest.height == step.node.parameters["height"]?.integer)
        #expect(coldAsset.mediaType == "image/png" && coldAsset.role == .result)
        #expect(coldAsset.metadata.width == imageRequest.width && coldAsset.metadata.height == imageRequest.height)
        // These are the generated-image declarations in Services, not inferred profile names from a preview.
        #expect(coldAsset.metadata.bitDepth == 8 && coldAsset.metadata.colorSpace == "sRGB")
        #expect(coldAsset.metadata.imageContentSHA256 == hash && coldAsset.metadata.imageContentSHA256 == ref.sha256)
        try await reopened.close(); try await f.source.close()
    }

    @Test func imagePendingAfterEarlierFailurePublishesBeforeUnavailableRetryModel() async throws {
        let f = try await imageRepairFixture(count: 3); let c = f.controller
        defer { try? f.restoreDestination() }
        await f.engine.configure(action: {
            let submitted = await f.engine.requests.count
            if submitted == 1 { throw DIssue("ordinary earlier candidate failure") }
            if submitted == 2 { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) }
        })
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last); let step = try #require(run.steps.last)
        let retained = try #require(c.services.retainedCandidates(stepID: step.id))
        try #require(retained.count == 3 && retained[0].error?.contains("ordinary earlier candidate failure") == true)
        #expect(retained[0].asset == nil && retained[1].asset == nil && retained[2].error == nil)
        let bytes = try f.backendPNG(attemptID: retained[1].attemptID)
        try f.restoreDestination(); await f.engine.configure(); f.probe.modelAvailable = false
        await c.resume(runID: run.id)
        let failed = try #require(c.runs.last?.steps.last)
        let recovered = try #require(failed.outputs["output"]?.candidates)
        let saved = try #require(recovered[1].asset)
        #expect(recovered[1].id == retained[1].id && recovered[1].attemptID == retained[1].attemptID)
        #expect(try await f.destination.workflowData(saved) == bytes)
        #expect(saved.sha256 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(recovered[0].asset == nil && recovered[2].asset == nil)
        #expect(c.runs.last?.status == .failed && failed.error?.contains("候选尚未全部完成") == true)
        #expect(f.probe.resolutions == 2 && f.probe.releases == 1)
        #expect(await f.engine.requests.count == 2)
        #expect(await f.destination.snapshot().assets.count == 1)
        #expect(!c.hasPendingSaves)
        try await c.close(); try await f.destination.close(); try await f.source.close()
    }

    @Test func imageControllerMixedRecoverySavesPendingBeforeMissingModelAndNeverClaimsCompletion() async throws {
        let f = try await imageRepairFixture(count: 3); let c = f.controller
        defer { try? f.restoreDestination() }
        await f.engine.configure(action: {
            if await f.engine.requests.count == 2 { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) }
        })
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last); let step = try #require(run.steps.last)
        let retained = try #require(c.services.retainedCandidates(stepID: step.id))
        try #require(retained.count == 3 && retained[0].asset != nil && retained[1].asset == nil && retained[2].error == nil)
        let bytes = try f.backendPNG(attemptID: retained[1].attemptID)
        #expect(await f.engine.requests.count == 2)
        try f.restoreDestination(); await f.engine.configure(); f.probe.modelAvailable = false
        await c.resume(runID: run.id)
        let failed = try #require(c.runs.last?.steps.last)
        let recovered = try #require(failed.outputs["output"]?.candidates)
        #expect(c.runs.last?.status == .failed && failed.status == .failed)
        #expect(failed.error?.contains("候选尚未全部完成") == true)
        #expect(c.errorMessage?.contains("controlled image model unavailable") == true)
        #expect(recovered.count == 3 && recovered[0].asset == retained[0].asset)
        let saved = try #require(recovered[1].asset)
        #expect(recovered[1].id == retained[1].id && recovered[1].attemptID == retained[1].attemptID)
        #expect(try await f.destination.workflowData(saved) == bytes)
        #expect(saved.sha256 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(recovered[2].asset == nil && recovered[2].error != nil)
        #expect(!c.services.hasPendingSaves && !c.hasPendingSaves)
        #expect(f.probe.resolutions == 2 && f.probe.releases == 1)
        #expect(await f.engine.requests.count == 2)
        #expect(await f.destination.snapshot().assets.count == 2)
        await c.resume(runID: run.id)
        #expect(await f.destination.snapshot().assets.count == 2)
        #expect(await f.engine.requests.count == 2)
        f.probe.modelAvailable = true
        await c.resume(runID: run.id)
        let completed = try #require(c.runs.last?.steps.last?.outputs["output"]?.candidates)
        #expect(c.runs.last?.status == .completed && completed.allSatisfy { $0.asset != nil })
        #expect(completed[0].asset == recovered[0].asset && completed[1].asset == saved)
        #expect(f.probe.resolutions == 4 && f.probe.releases == 2)
        #expect(await f.engine.requests.count == 3)
        let lastRequest = try #require(await f.engine.requests.last)
        if let input = try lastRequest.input.frozenImage() { #expect(input.prompt == "frozen image prompt" && input.seed == 44) }
        else { Issue.record("Expected missing image candidate") }
        await c.resume(runID: run.id)
        #expect(await f.destination.snapshot().assets.count == 3)
        #expect(await f.engine.requests.count == 3)
        try await c.close(); try await f.destination.close()
        let reopened = try await ProjectStore.open(at: f.destination.rootURL)
        #expect(try await reopened.workflowData(saved) == bytes)
        #expect(await reopened.snapshot().assets.count == 3)
        try await reopened.close(); try await f.source.close()
    }

    @Test(arguments: ["call", "digest", "kind", "schema", "scalarAlias"])
    func containerSourcesRejectForgedSavedIdentity(change: String) async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture()
        let record = try #require(c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)])).calls.first)
        let exact = try WorkflowRuntimeAssetSource.capture(record, port: "preview")
        var source = exact
        if change == "call" { source = try .init(call: .init(address: .init(runID: UUID()), stepID: record.id), port: "input", value: record.step.inputs["input"]!, input: true) }
        if change == "digest" { source = try .init(call: exact.call, port: exact.port, value: .data(.text("changed")), input: true) }
        if change == "scalarAlias" {
            var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(exact)) as? [String: Any])
            object["itemID"] = "value"
            source = try JSONDecoder().decode(WorkflowRuntimeAssetSource.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(throws: (any Error).self) { try source.resolve(in: c.runs) }
        }
        var node = try #require(c.registry.operation(WorkflowAssetContainer.sourceID)).definition.makeNode()
        node.librarySources = [.runtime(source)]; node.parameters["kind"] = .text(change == "kind" ? "image" : "text")
        node.dataConfiguration = .init(schema: change == "schema" ? .boolean : .text)
        let before = try #require(try await store.workflowState().archive)
        let graph = WorkflowGraph(nodes: [node])
        await #expect(throws: (any Error).self) { try await store.saveWorkflow(graphs: before.graphs + [graph], runs: before.runs, expectedRevision: before.revision) }
        #expect(try await store.workflowState().archive == before)
        node.librarySources = [.runtime(exact)]; node.parameters["kind"] = .text("text"); node.dataConfiguration = .init(schema: .text)
        let valid = WorkflowGraph(nodes: [node])
        _ = try await store.saveWorkflow(graphs: before.graphs + [valid], runs: before.runs, expectedRevision: before.revision)
        await c.load(); c.selectedGraphID = valid.id
        await c.run(target: node.id, only: false)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.runs.last?.steps.last?.outputs["output"] == record.step.inputs["input"])
        #expect(Array(c.runs.prefix(before.runs.count)) == before.runs)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }

    @Test func containerDropRejectsChangedOriginalBeforeRegistration() async throws {
        let (root, store, engine, c) = try await fixture()
        let file = root.appendingPathComponent("source.png")
        try workflowFixturePNG(width: 512, height: 512).write(to: file)
        let document = try #require(await store.snapshot().documents.first?.id)
        let imported = try await store.importImageReference(at: file, name: "original", documentID: document)
        let asset = try #require(imported.assets.first)
        await c.load()
        let token = try await store.readOnlyAsset(id: asset.id).token
        let before = try await store.workflowState().archive
        let storedFile = store.rootURL.appendingPathComponent(token.relativePath)
        let original = try Data(contentsOf: storedFile)
        try workflowFixturePNG(width: 768, height: 512).write(to: storedFile)
        await #expect(throws: (any Error).self) { try await store.pinWorkflowAsset(asset.id, expected: token) }
        #expect(try await store.workflowState().archive == before)
        try original.write(to: storedFile)
        #expect(try await store.readOnlyAsset(id: asset.id).token == token)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }

    @Test func templatePlanningRequiresAnOfferedLanguageModel() async throws {
        let (_, store, _, c) = try await fixture()
        c.addBlankGraph()
        let before = c.graphs.count
        let supplied = WorkflowModelRoutes.offersOperation("d.model.language")
        #expect(c.canAddLanguageExample(.images) == supplied)
        #expect(c.canAddLanguageExample(.multimodal) == supplied)
        #expect(c.canAddLanguageExample(.data))
        c.addLanguageExample(.images)
        #expect(c.graphs.count == before + (supplied ? 1 : 0))
        try await c.close()
        try await store.close()
    }

    @Test(arguments: [false, true])
    func onlyExplicitRandomPreventsReuseOfPreviousSeed(random: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var node = try #require(c.registry.operation("d.image.generate")).definition.makeNode()
        node.parameters["promptText"] = .text("CPU repeated seed fixture")
        node.parameters["count"] = .integer(1)
        node.parameters["randomSeed"] = .flag(random)
        node.parameters["seed"] = .text("11")
        let graph = WorkflowGraph(nodes: [node])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        var seed: UInt64 = 0
        c.batchSeedSource = { seed += 11; return seed }
        await c.run(target: node.id, only: false)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let original = try #require(c.runs.last)
        await c.run(target: node.id, only: false)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let next = try #require(c.runs.last)
        #expect(c.runs.count == 2 && c.runs.first == original)
        let requests = await engine.requests
        #expect(requests.count == (random ? 2 : 1))
        let seeds = try requests.compactMap { try $0.input.frozenImage()?.seed }
        #expect(seeds == (random ? [11, 22] : [11]))
        #expect((original.steps.last?.outputs == next.steps.last?.outputs) == !random)
        try await c.close(); try await store.close()
    }
}
