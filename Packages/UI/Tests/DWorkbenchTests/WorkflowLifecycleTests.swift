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

private actor WorkflowSubmitGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var opened = false
    private(set) var entered = false
    func wait() async { entered = true; if opened { return }; await withCheckedContinuation { waiting = $0 } }
    func open() { opened = true; waiting?.resume(); waiting = nil }
}
@MainActor private final class WorkflowSaveSwitch { var fails = true }

extension WorkflowLifecycleTests {
    @Test func r5DevPreflightBeforeInstallationLookup() async throws {
        try await checkImageSupply(operation: WorkflowModelRoutes.fluxDev, modelRevision: FluxDevRegistration.revision,
                                   offered: FluxDevRegistration.offered)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_R51_EXPECT_INK"] != nil))
    func r51CompiledInkAvailabilityAndHistory() async throws {
        let ink = try #require(CompiledImageRegistration.all.first { $0.id == "mnist-ink-f32" })
        let entry = try #require(try ModelCatalog.entries().first { $0.id == ink.id })
        let expected = try #require(ProcessInfo.processInfo.environment["D_R51_EXPECT_INK"].flatMap(Bool.init))
        try #require(ink.offered == expected)
        try await checkImageSupply(operation: #require(entry.workflowProfileID), modelRevision: entry.revision, offered: expected)
    }

    private func checkImageSupply(operation: String, modelRevision: String, offered: Bool) async throws {
        let (_, store, engine, controller) = try await fixture()
        let session = WorkbenchSession(engine: engine, backendID: "image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        var resolutions = 0
        let services = WorkflowServices(store: store, session: session) { _, _ in
            resolutions += 1
            throw WorkflowIssue("Offline fixture", code: "state.failure.installedModelRequiredForNode")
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
        } catch let issue as WorkflowIssue { #expect(issue.code == expected) }
        do {
            _ = try await services.prepare(WorkflowGraph(nodes: [node]), nodes: [node.id])
            Issue.record("Missing installation accepted during preparation")
        } catch let issue as WorkflowIssue { #expect(issue.code == expected) }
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

    @Test(arguments: [false, true])
    func batchFourAttemptsContinueTwoByThreeWithoutReplayingPrefix(nested: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("fixed input"))
        let first = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let second = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let output = try #require(c.registry.operation("d.value.return")).definition.makeNode()
        var graph = WorkflowGraph(nodes: [input, first, second, output], connections: [
            .init(sourceNode: input.id, targetNode: first.id), .init(sourceNode: first.id, targetNode: second.id),
            .init(sourceNode: second.id, targetNode: output.id)])
        var tools: [WorkflowToolDefinition] = []
        if nested {
            var body = WorkflowGraph(nodes: [input, first], connections: [.init(sourceNode: input.id, targetNode: first.id)])
            body.interface = .init(outputs: [.init(name: "output", nodeID: first.id, schema: .text)])
            let tool = WorkflowToolDefinition(name: "inner gate", graph: body); tools = [tool]
            var invoke = try #require(c.registry.operation("d.control.invoke")).definition.makeNode()
            invoke.control = .invoke(.init(id: tool.id, version: 1, digest: try WorkflowPlanCompiler.digest(tool)))
            graph = .init(nodes: [invoke, second, output], connections: [
                .init(sourceNode: invoke.id, targetNode: second.id), .init(sourceNode: second.id, targetNode: output.id)])
        }
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision, tools: tools)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(output.id), pins: [], repetitions: 4,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        #expect(c.runs.count == 4 && c.runs.allSatisfy { $0.planCheckpoint?.records.isEmpty == true })
        await c.runBatchStage(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.batchStages.first?.attempts.map(\.state) == [.waiting, .waiting, .waiting, .waiting])
        let parents = [c.runs[0].id, c.runs[2].id]
        for (i, id) in parents.enumerated() {
            let record = try #require(c.callRecords(runID: id).first { $0.step.node.id == first.id })
            #expect(record.address.path.count == (nested ? 3 : 1))
            await c.decideHuman(stepID: record.id, value: .text("selected-\(i)"), expectedTask: try #require(record.step.humanTask))
            try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        }
        let frozenParents = c.runs
        let next = try await c.createNextBatchStage(parentRunIDs: parents, repetitions: 3)
        #expect(c.runs.count == 10)
        await c.runBatchStage(next)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(Array(c.runs.prefix(4)) == frozenParents)
        #expect(c.batchStages.last?.attempts.allSatisfy { $0.state == .waiting } == true)
        for child in c.runs.suffix(6) {
            let prefix = try #require(child.planCheckpoint?.records.first { $0.step.node.id == first.id })
            let parent = try #require(frozenParents.first { $0.id == child.batchParent?.runID })
            let old = try #require(parent.planCheckpoint?.records.first { $0.step.node.id == first.id })
            #expect(prefix.id != old.id && prefix.step.humanTask?.id == prefix.id)
            #expect(prefix.step.outputs == old.step.outputs)
            let waiting = try #require(child.planCheckpoint?.records.first { $0.step.node.id == second.id })
            #expect(waiting.step.status == .waiting && waiting.step.inputs["input"] == prefix.step.outputs["output"])
        }
        #expect(await engine.requests.isEmpty) // CPU control-flow evidence, no model claim.
        let saved = try #require(try await store.workflowState().archive)
        #expect(saved.version == 3 && saved.batchStages == c.batchStages)
        try await c.close()
        let finalSaved = try #require(try await store.workflowState().archive)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let cold = try #require(try await reopened.workflowState().archive)
        #expect(cold == finalSaved)
        try await reopened.close()
    }

    @Test(arguments: ["map", "loop"])
    func batchNestedDynamicGateKeepsFullAddressAndContinuesOtherAttempts(kind: String) async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: kind == "map" ? .list(element: .text, items: [.init(id: "first", value: .text("start")), .init(id: "second", value: .text("later"))]) : .text("start"))
        var argument = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        let publicName = kind == "map" ? "item" : "state"
        argument.parameters["publicName"] = .text(publicName); argument.dataConfiguration = .init(value: .text("unused"), schema: .text)
        let human = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        var body = WorkflowGraph(nodes: [argument, human], connections: [.init(sourceNode: argument.id, targetNode: human.id)])
        body.interface = .init(inputs: [.init(publicName, .text)], outputs: [.init(name: "output", nodeID: human.id, schema: .text)])
        var control = try #require(c.registry.operation("d.control." + kind)).definition.makeNode()
        control.control = kind == "map" ? .map(body: body, continueOnFailure: false) : .loop(body: body, stateSchema: .text, maximumIterations: 3, until: .init(comparison: .equals, value: .text("stop")))
        let after = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let graph = WorkflowGraph(nodes: [input, control, after], connections: [.init(sourceNode: input.id, targetNode: control.id), .init(sourceNode: control.id, targetNode: after.id)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(after.id), pins: [], repetitions: 2, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.batchStages.first?.attempts.allSatisfy { $0.state == .waiting } == true)
        let parent = try #require(c.runs.first)
        let gate = try #require(parent.planCheckpoint?.records.first { $0.step.node.id == human.id })
        #expect(gate.address.path.count == 3)
        await c.decideHuman(stepID: gate.id, value: .text("stop"), expectedTask: try #require(gate.step.humanTask))
        let next = try await c.createNextBatchStage(parentRunIDs: [parent.id], repetitions: 2)
        await c.runBatchStage(next)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        for child in c.runs.suffix(2) {
            let cp = try #require(child.planCheckpoint)
            let inherited = try #require(cp.records.first { $0.address.path == gate.address.path })
            #expect(inherited.step.outputs["output"] == .data(.text("stop")))
            let waiting = try #require(cp.records.first { $0.step.status == .waiting })
            #expect(waiting.step.node.id == (kind == "map" ? human.id : after.id))
            #expect(waiting.address.path != inherited.address.path)
        }
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }

    @Test func batchSaveOnlyKeepsInvalidStructuredRawAsFailure() async throws {
        let (root, store, engine, c) = try await fixture()
        var node = try #require(c.registry.operation("d.model.language")).definition.makeNode()
        node.parameters["outputMode"] = .text("json"); node.dataConfiguration = .init(schema: .record([.init("required", .text)]))
        let graph = WorkflowGraph(nodes: [node]); let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(node.id), pins: [], repetitions: 2, expectedGraphID: graph.id, expectedRevision: graph.revision)
        let moved = root.appendingPathComponent("temporarily-unavailable.dproject")
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        let work = Task { await c.runBatchStage(stage) }
        try await waitForRepairGate(gate)
        try FileManager.default.moveItem(at: store.rootURL, to: moved)
        await gate.open(); await work.value
        try FileManager.default.moveItem(at: moved, to: store.rootURL)
        #expect(c.services.hasPendingSaves)
        await c.retryBatchSaving(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.batchStages.first?.attempts.map(\.state) == [.failed, .queued])
        let raw = try #require(c.runs.first?.steps.first?.outputs["raw"]?.asset)
        #expect(!(try await store.workflowText(raw)).isEmpty)
        #expect(await engine.requests.count == 1)
        #expect(c.runs[1].planCheckpoint?.records.isEmpty == true)
        try await c.close(); try await store.close()
    }

    @Test(arguments: [false, true])
    func finishedBatchLoadKeepsSavedState(waiting: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("preserved"))
        let human = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let graph = WorkflowGraph(nodes: waiting ? [input, human] : [input],
            connections: waiting ? [.init(sourceNode: input.id, targetNode: human.id)] : [])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(waiting ? human.id : input.id), pins: [],
            repetitions: 1, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        let saved = try #require(try await store.workflowState().archive)
        try #require(saved.batchStages?.first?.state == .finished)
        let manifest = try Data(contentsOf: store.rootURL.appendingPathComponent("project.json"))
        c.deactivateAfterClose()
        let cold = WorkflowController(services: c.services)
        await cold.load()
        #expect(cold.savePresentation == "saved")
        #expect(cold.batchStages == saved.batchStages && cold.runs == saved.runs)
        #expect(try await store.workflowState().archive == saved)
        #expect(try Data(contentsOf: store.rootURL.appendingPathComponent("project.json")) == manifest)
        #expect(await engine.requests.isEmpty)
        try await cold.close(); try await store.close()
    }

    @Test(arguments: [false, true])
    func batchColdLoadReconcilesDurableCheckpointBeforeLedger(waiting: Bool) async throws {
        let (_, store, _, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("fixed"))
        let human = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let graph = WorkflowGraph(nodes: waiting ? [input, human] : [input], connections: waiting ? [.init(sourceNode: input.id, targetNode: human.id)] : [])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(waiting ? human.id : input.id), pins: [], repetitions: 1,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        var archive = try #require(try await store.workflowState().archive)
        archive.batchStages![0].attempts[0].state = .dispatched; archive.batchStages![0].state = .running
        _ = try await store.saveWorkflow(graphs: archive.graphs, runs: archive.runs, expectedRevision: archive.revision, tools: archive.tools, batchStages: archive.batchStages)
        c.deactivateAfterClose()
        let next = WorkflowController(services: c.services); await next.load()
        #expect(next.readOnlyReason == nil)
        #expect(next.batchStages.first?.attempts.first?.state == (waiting ? .waiting : .completed))
        #expect(next.batchStages.first?.state == .finished && !next.isRunning)
        #expect(next.savePresentation == "unsaved") // Actual recovery still needs persistence.
        try await next.close(); try await store.close()
    }

    @Test func graphToolPublicationIsAtomicVersionedAndKeepsOldInstance() async throws {
        let (_, store, _, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("unchanged"))
        var graph = WorkflowGraph(nodes: [input])
        graph.interface = .init(outputs: [.init(name: "output", nodeID: input.id, schema: .text)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let registration = WorkflowToolRegistration(purpose: "fixed text", outputLabels: ["output": "Result"])
        let archiveBeforeName = try await store.workflowState().archive
        for invalidName in ["", "  ", String(repeating: "x", count: 257), String(repeating: "字", count: 86)] {
            do {
                try await c.publishGraphTool(name: invalidName, registration: registration, expectedGraphID: graph.id, expectedRevision: graph.revision)
                Issue.record("Invalid name was published")
            } catch { #expect((error as? WorkflowIssue)?.code == "workflow.language.tools.invalidName") }
            #expect(c.graph == graph && c.tools.isEmpty)
            #expect(try await store.workflowState().archive == archiveBeforeName)
        }
        try await c.publishGraphTool(name: "Named tool", registration: registration, expectedGraphID: graph.id, expectedRevision: graph.revision)
        let first = try #require(c.tools.first)
        c.addTool(first); let instance = try #require(c.graph?.nodes.last)
        let reference = WorkflowToolReference(id: first.id, version: first.version, digest: try WorkflowPlanCompiler.digest(first))
        c.creationText = { key, fallback in key == "workflow.language.tools.copySuffix" ? "· 编辑副本" : fallback }
        c.openToolCopy(reference)
        let copy = try #require(c.graph)
        #expect(copy.toolSource == reference && copy.name == "Named tool · 编辑副本")
        c.beforeHistorySave = { throw WorkflowIssue("publication failure") }
        await #expect(throws: (any Error).self) {
            try await c.publishGraphTool(name: "Named tool", registration: registration, expectedGraphID: copy.id, expectedRevision: copy.revision)
        }
        #expect(c.tools == [first] && c.graph == copy)
        c.beforeHistorySave = {}
        try await c.publishGraphTool(name: "Named tool", registration: registration, expectedGraphID: copy.id, expectedRevision: copy.revision)
        #expect(c.tools.count == 2 && c.tools[1].id == first.id && c.tools[1].version == 2)
        #expect(c.tools[0] == first && c.graphs.flatMap(\.nodes).contains(instance))
        #expect(c.registry.definition(for: instance, tools: c.tools)?.outputs.first?.title == "Result")
        c.undo(); #expect(c.tools == [first]); c.redo(); #expect(c.tools.count == 2)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let cold = try #require(try await reopened.workflowState().archive)
        #expect(cold.tools?.count == 2 && cold.graphs.first(where: { $0.id == copy.id })?.toolSource == reference)
        try await reopened.close()
    }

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

    @Test func historyRetirementPreservesSnapshotWithUnknownAttribute() async throws {
        let (root, store, _, c) = try await fixture()
        c.addBlankGraph()
        try await c.close() // Seed the ownership ledger before publishing the marked generation.
        let directory = store.rootURL.appendingPathComponent("Workflows")
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        let key = "org.example.D.fixture", marker = Data("keep".utf8)
        _ = try await store.publishWorkflowAsset(data: Data("sample".utf8), mediaType: "text/plain", metadata: .init(),
            name: "Source", parents: [], operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: UUID(),
            checkpoint: { point in
                guard case .snapshotDurable = point else { return }
                // Set it before the ledger captures ctime so a later fingerprint change cannot mask the check.
                let added = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)).subtracting(before)
                try #require(added.count == 1)
                let file = directory.appendingPathComponent(try #require(added.first))
                let result = marker.withUnsafeBytes {
                    setxattr(file.path, key, $0.baseAddress, $0.count, 0, XATTR_CREATE | XATTR_NOFOLLOW)
                }
                try #require(result == 0)
            })
        let markedPointer = try #require(await store.snapshot().workflowSnapshot)
        let marked = store.rootURL.appendingPathComponent(markedPointer.relativePath)
        let bytes = try Data(contentsOf: marked)
        var archive = try #require(try await store.workflowState().archive)
        var graph = try #require(archive.graphs.first)
        func save(_ name: String) async throws {
            graph.name = name
            archive = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision)
        }
        try await save("plain")
        let plain = try #require(await store.snapshot().workflowSnapshot)
        try await save("previous")
        try await save("current")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: root.appendingPathComponent("history.dbackup")))
        #expect(ticket.count == 1)
        #expect(try await store.retireArchivedSnapshots(ticket) == 1)
        #expect(!FileManager.default.fileExists(atPath: store.rootURL.appendingPathComponent(plain.relativePath).path))
        #expect(try Data(contentsOf: marked) == bytes)
        var value = Data(count: marker.count)
        let count = value.withUnsafeMutableBytes { getxattr(marked.path, key, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        #expect(count == marker.count && value == marker)
        try await store.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_R3_LONG_HISTORY"] == "1"))
    func historyHundredRuns() async throws {
        let (parent, store, _, controller) = try await fixture()
        let root = store.rootURL
        func size(_ url: URL) throws -> Int64 {
            let list = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey,.fileSizeKey]))
            var total: Int64 = 0
            for case let child as URL in list {
                let values = try child.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey])
                if values.isRegularFile == true { total += Int64(try #require(values.fileSize)) }
            }
            return total
        }
        func available() throws -> Int64 {
            let values = try FileManager.default.attributesOfFileSystem(forPath: root.path)
            return try #require(values[.systemFreeSize] as? NSNumber).int64Value
        }
        let start = try size(root), startFree = try available()
        controller.addExample("text")
        let node = try #require(controller.graph?.nodes.first)
        try #require(node.operationID == "d.text.input")
        for i in 1...100 {
            controller.setParameter(nodeID: node.id, key: "text", value: .text("entry-\(i)"))
            await controller.run(target: node.id, only: false)
            try #require(controller.errorMessage == nil, Comment(rawValue: controller.errorMessage ?? ""))
            let run = try #require(controller.runs.last)
            try #require(controller.runs.count == i && run.status == .completed)
            try #require(run.steps.contains { $0.node.id == node.id && $0.node.parameters["text"] == .text("entry-\(i)") })
        }
        try await controller.close()
        let archive = try #require(try await store.workflowState().archive)
        try #require(Set(archive.runs.map(\.id)).count == 100)
        let peak = try size(root)
        let backup = parent.appendingPathComponent("R3.dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: backup))
        try #require(ticket.count > 0)
        let retired = try await store.retireArchivedSnapshots(ticket)
        #expect(retired == ticket.count)
        try await store.close()
        let after = try size(root)
        for _ in 0..<20 {
            let next = try await ProjectStore.open(at: root)
            #expect(try await next.workflowState().archive == archive)
            try await next.close()
        }
        let end = try size(root)
        #expect(end == after)
        let saved = try size(backup), finalFree = try available()
        print("R3_RUNS bytes start=\(start) after100=\(peak) retired=\(retired) afterArchive=\(after) after20=\(end) backup=\(saved) freeStart=\(startFree) freeEnd=\(finalFree)")
        let copy = parent.appendingPathComponent("Reopened.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: copy)
        let other = try await ProjectStore.open(at: copy)
        var restored = try #require(try await other.workflowState().archive)
        try #require(restored.runs == archive.runs && !restored.graphs.isEmpty)
        restored.graphs[0].name = "After recovery"
        _ = try await other.saveWorkflow(graphs: restored.graphs, runs: restored.runs, expectedRevision: restored.revision)
        try await other.close()
        let again = try await ProjectStore.open(at: copy)
        #expect(try await again.workflowState().archive?.graphs.first?.name == "After recovery")
        try await again.close()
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

    @Test(arguments: [false, true], [false, true])
    func pinnedLegacyWaitingDecidesAfterReopenWithoutUsingCurrentInput(image: Bool, changeAfterWaiting: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(WorkflowRegistry.standard.operation("d.text.input")).definition.makeNode()
        input.parameters["text"] = .text("A 原始 👩🏽‍🎨 e\u{301}")
        var generate = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        generate.parameters["count"] = .integer(1)
        let human = try #require(WorkflowRegistry.standard.operation(image ? "d.asset.choose" : "d.text.confirm")).definition.makeNode()
        let graph = WorkflowGraph(nodes: image ? [input, generate, human] : [input, human], connections: image ? [
            .init(sourceNode: input.id, targetNode: generate.id, targetPort: "prompt"),
            .init(sourceNode: generate.id, targetNode: human.id)
        ] : [.init(sourceNode: input.id, targetNode: human.id)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load(); await c.run(target: image ? generate.id : input.id, only: false)
        try #require(c.errorMessage == nil)
        let source = try #require(c.runs.last)
        let call = try #require(source.planCheckpoint?.records.last)
        c.setParameter(nodeID: input.id, key: "text", value: .text("B current prompt"))
        let edited = try #require(c.graph)
        let pin = WorkflowHistoricalInput(destinationNodeID: human.id, destinationPort: "input",
            sourceCall: .init(address: call.address, stepID: call.id), sourcePort: "output")
        await c.runScoped(.only(human.id), pins: [pin], expectedGraphID: edited.id, expectedRevision: edited.revision)
        try #require(c.errorMessage == nil)
        let waiting = try #require(c.runs.last?.steps.first)
        try #require(waiting.status == .waiting)
        #expect(waiting.inputs["input"] == call.step.outputs["output"])
        let draft = "人工草稿 👩🏽‍🎨 e\u{301}"
        if !image { c.editReviewText(stepID: waiting.id, text: draft) }
        await c.save(); try await c.close(); try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: reopened, session: session, resolveModel: { _, _ in
            throw WorkflowIssue("Deciding a historical wait must not resolve a model")
        })
        let recovered = WorkflowController(services: services); await recovered.load()
        #expect(recovered.runs.first == source)
        #expect(recovered.runs.last?.steps.first?.decision == nil)
        if !image { #expect(recovered.runs.last?.steps.first?.reviewTextDraft == draft) }
        let before = try #require(try await reopened.workflowState().archive)
        if changeAfterWaiting {
            // Both kinds of changes must invalidate the wait, even though its historical pin is valid.
            if image { recovered.disconnect(try #require(recovered.graph?.connections.last?.id)) }
            else { recovered.setParameter(nodeID: input.id, key: "text", value: .text("C changed after waiting")) }
        }
        let candidate = waiting.outputs["preview"]?.candidates.first
        await recovered.decide(stepID: waiting.id, accept: true, text: image ? nil : draft,
            candidateID: candidate?.id, acceptPartial: false)
        #expect(recovered.runs.first == source)
        #expect(await engine.requests.count == (image ? 1 : 0))
        #expect(recovered.runs.count == 2)
        if changeAfterWaiting {
            #expect(recovered.errorMessage?.contains("过期") == true)
            #expect(recovered.runs.last?.steps.first?.decision == nil)
            #expect(try await reopened.workflowState().archive?.assets == before.assets)
        } else {
            try #require(recovered.errorMessage == nil)
            let decided = try #require(recovered.runs.last?.steps.first)
            #expect(decided.status == .completed && decided.decision?.accepted == true)
            #expect(recovered.graph?.nodes.first?.parameters["text"] == .text("B current prompt"))
            if image { #expect(decided.outputs["output"]?.asset == candidate?.asset) }
            else { #expect(try await services.readText(try #require(decided.outputs["output"]?.asset)) == draft) }
            await recovered.decide(stepID: waiting.id, accept: true, text: "duplicate", candidateID: candidate?.id, acceptPartial: false)
            #expect(recovered.runs.last?.steps.first == decided)
        }
        try await recovered.close(); try await reopened.close()
    }

    @Test func retainedDerivativeDoesNotBlockOriginalFailedCallRetry() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text")
        let target = try #require(c.graph?.nodes.first { $0.operationID == "d.text.rewrite" })
        await engine.configure(failure: .invalidRequest("controlled first failure"))
        await c.run(target: target.id, only: false)
        let original = try #require(c.runs.last)
        let call = try #require(original.planCheckpoint?.records.first { $0.step.node.id == target.id })
        try #require(call.step.status == .failed && call.step.inputsBound == true)
        await engine.configure()
        await c.rerunCall(.init(address: call.address, stepID: call.id))
        try #require(c.errorMessage == nil)
        let derivative = try #require(c.runs.last)
        await c.resume(runID: original.id)
        try #require(c.errorMessage == nil)
        #expect(c.runs.first?.status == .completed)
        #expect(c.runs.last == derivative)
        // Rewrite does not freeze an actual seed. A separate derivative
        // therefore cannot satisfy the old failed call, even with identical input.
        #expect(await engine.requests.count == 3)
        let retried = try #require(c.runs.first?.steps.last)
        #expect(retried.status == .completed)
        #expect(!retried.outputs.isEmpty && retried.outputs != derivative.steps.first?.outputs)
        #expect(try await store.workflowState().archive?.runs == c.runs)
        try await c.close(); try await store.close()
    }

    @Test(arguments: [false, true])
    func nestedAndDerivedHumanCallsCanDecideWithoutResumingOriginal(legacy: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(WorkflowRegistry.standard.operation(legacy ? "d.text.input" : "d.value.input")).definition.makeNode()
        if legacy { input.parameters["text"] = .text("original") } else { input.dataConfiguration = .init(value: .text("original")) }
        let human = try #require(WorkflowRegistry.standard.operation(legacy ? "d.text.confirm" : "d.control.human")).definition.makeNode()
        var body = WorkflowGraph(nodes: [input, human], connections: [.init(sourceNode: input.id, targetNode: human.id)])
        body.interface = .init(outputs: [.init(name: "output", nodeID: human.id, schema: legacy ? .asset(.text) : .text)])
        let tool = WorkflowToolDefinition(name: "review tool", graph: body)
        var invoke = try #require(WorkflowRegistry.standard.operation("d.control.invoke")).definition.makeNode()
        invoke.control = .invoke(.init(id: tool.id, version: tool.version, digest: try WorkflowPlanCompiler.digest(tool)))
        let graph = WorkflowGraph(nodes: [invoke])
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision, tools: [tool])
        await c.load(); await c.run(target: invoke.id, only: false)
        try #require(c.errorMessage == nil)
        let waiting = try #require(c.runs.last?.planCheckpoint?.records.first { $0.step.node.id == human.id })
        try #require(waiting.step.status == .waiting)
        if legacy {
            c.editReviewText(stepID: waiting.id, text: "approved")
            await c.decide(stepID: waiting.id, accept: true, text: "approved", candidateID: nil, acceptPartial: false)
        } else {
            await c.decideHuman(stepID: waiting.id, value: .text("approved"), expectedTask: try #require(waiting.step.humanTask))
        }
        try #require(c.errorMessage == nil)
        let original = try #require(c.runs.last)
        let completed = try #require(original.planCheckpoint?.records.first { $0.id == waiting.id })
        try #require(completed.step.status == .completed)
        await c.rerunCall(.init(address: completed.address, stepID: completed.id))
        try #require(c.errorMessage == nil)
        let derived = try #require(c.runs.last)
        let newWaiting = try #require(derived.steps.first)
        try #require(newWaiting.status == .waiting && newWaiting.id != waiting.id)
        if legacy {
            c.editReviewText(stepID: newWaiting.id, text: "new decision")
            await c.decide(stepID: newWaiting.id, accept: true, text: "new decision", candidateID: nil, acceptPartial: false)
        } else {
            await c.decideHuman(stepID: newWaiting.id, value: .text("new decision"), expectedTask: try #require(newWaiting.humanTask))
        }
        try #require(c.errorMessage == nil)
        await c.resume(runID: derived.id)
        try #require(c.errorMessage == nil)
        #expect(c.runs.last?.status == .completed && c.runs[0] == original)
        #expect(await engine.requests.isEmpty)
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

    @Test func concreteMapCallCreatesIndependentHistoryWithoutChangingParent() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addLanguageExample(.data)
        let target = try #require(c.graph?.nodes.first { $0.title == "返回数据结果" })
        await c.run(target: target.id, only: false)
        try #require(c.errorMessage == nil)
        let original = try #require(c.runs.last)
        let call = try #require(original.planCheckpoint?.records.first {
            $0.address.path.contains { if case .item = $0 { true } else { false } } && c.canRerunCall($0)
        })
        var fail = true
        c.beforeHistorySave = { if fail { throw WorkflowIssue("controlled derived history failure") } }
        await c.rerunCall(.init(address: call.address, stepID: call.step.id))
        try #require(c.hasPendingSaves)
        let pendingID = try #require(c.runs.last?.id)
        fail = false; await c.save(); await c.resume(runID: pendingID)
        try #require(c.errorMessage == nil)
        let derived = try #require(c.runs.last)
        #expect(c.runs.count == 2 && c.runs[0] == original)
        #expect(derived.id != original.id && derived.steps.count == 1)
        #expect(derived.steps[0].id != call.step.id)
        #expect(derived.steps[0].outputs == call.step.outputs)
        #expect(derived.scope?.originCall == .init(address: call.address, stepID: call.step.id))
        #expect(c.presentationRootGraphID(for: derived.id) == original.graph.id)
        c.selectedGraphID = nil
        #expect(c.revealRunForPresentation(derived.id))
        #expect(c.rootGraph?.id == original.graph.id && c.bodyPath.isEmpty)
        #expect(c.runs == [original, derived])
        #expect(c.presentationStep(nodeID: call.step.node.id, runID: derived.id)?.id == derived.steps[0].id)
        #expect(c.presentationStep(nodeID: call.step.node.id, runID: original.id)?.id == original.planCheckpoint?.records.last(where: { $0.step.node.id == call.step.node.id })?.step.id)
        #expect(await engine.requests.isEmpty)
        try await c.close(); let url = store.rootURL; try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowState().archive?.runs == [original, derived])
        try await reopened.close()
    }
}

private actor WorkflowFixtureEngine: InferenceEngine {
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
        case .image(let input):
            let images = requests.filter { if case .image = $0.input { true } else { false } }
            if failSecondImage && images.count == 2 { throw WorkflowIssue("controlled candidate failure") }
            let folder = directory.appendingPathComponent(request.id.uuidString + "-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("image.png")
            try workflowFixturePNG(width: input.width, height: input.height).write(to: url)
            let artifact = ArtifactReference(url: url, mediaType: "image/png")
            outputs = [.artifact(artifact)]; result = .init(artifacts: [artifact], metadata: ["fixture":"CPU"])
        default: throw WorkflowIssue("fixture unsupported")
        }
        var record = InferenceExecutionRecord(request: request,
            backend: .init(id: backendID, version: "fixture", capabilities: [request.input.capability]), budget: 50)
        record.decision = .allowOnce; record.method = .layered; record.state = .completed; record.executionStarted = true
        let capturedRecord = recordsEnabled ? record : nil // Controlled history fixture, not inference/permission evidence.
        return InferenceRun(id: request.id, events: AsyncThrowingStream { c in outputs.forEach { c.yield($0) }; c.finish() },
                            cancel: {}, outcome: { .completed(result) }, executionRecord: { capturedRecord })
    }
}
private func workflowFixturePNG(width: Int = 16, height: Int = 12) throws -> Data {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5)); context.fill(.init(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage()); let data = NSMutableData()
    let target = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(target, image, nil); #expect(CGImageDestinationFinalize(target)); return data as Data
}

@Suite("M0 workflow durable lifecycle", .serialized) @MainActor
struct WorkflowLifecycleTests {
    @Test func extractedTextAssetsExecuteAndPersistWithoutChangingOldTools() async throws {
        let (_, store, engine, controller) = try await fixture()
        var results: [(WorkflowAssetReference, String)] = []
        for (index, text) in ["", "原件 e\u{301} 👩🏽‍🎨"].enumerated() {
            let oldTools = controller.tools
            controller.addBlankGraph(name: "Text boundary \(index)")
            controller.addNode(operationID: "d.text.input")
            let input = try #require(controller.selectedNode)
            controller.setParameter(nodeID: input.id, key: "text", value: .text(text))
            let graph = try #require(controller.graph)
            let schema = try #require(WorkflowToolEditing.outputSchemaProposal(for: input, port: "output", registry: controller.registry, tools: controller.tools))
            #expect(schema == .asset(.text))
            controller.selectedNodeIDs = [input.id]
            controller.extractSelection(name: "Asset tool \(index)", inputs: [],
                outputs: [.init(name: "answer", nodeID: input.id, schema: schema)],
                expectedGraphID: graph.id, expectedRevision: graph.revision)
            #expect(controller.errorMessage == nil)
            let invocation = try #require(controller.selectedNodeID)
            await controller.run(target: invocation, only: false)
            let run = try #require(controller.runs.last)
            #expect(run.status == .completed)
            let asset = try #require(run.steps.first { $0.node.id == invocation }?.outputs["answer"]?.asset)
            #expect(try await controller.services.readText(asset) == text)
            results.append((asset, text))
            #expect(Array(controller.tools.prefix(oldTools.count)) == oldTools)
            try await controller.saveExplicitEdits()
        }
        let savedTools = controller.tools, savedRuns = controller.runs
        try await controller.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let archive = try #require(try await reopened.workflowState().archive)
        #expect(archive.tools == savedTools)
        #expect(archive.runs == savedRuns)
        for (asset, text) in results { #expect(try await reopened.workflowText(asset) == text) }
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
    }

    @Test func registeredToolPublicationIsAtomicAndUndoIncludesDefinition() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addBlankGraph(name: "registration")
        c.addNode(operationID: "d.value.input")
        let input = try #require(c.selectedNodeID)
        c.setDataConfiguration(nodeID: input, value: .init(value: .text("kept")))
        c.addNode(operationID: "d.value.return")
        let output = try #require(c.selectedNodeID)
        c.connect(source: input, sourcePort: "output", target: output, targetPort: "input")
        try await c.saveExplicitEdits()
        let before = try #require(c.graph)
        c.selectedNodeIDs = [output]
        let registration = WorkflowToolRegistration(purpose: "Return the exact input", inputLabels: ["input": "Content"], outputLabels: ["answer": "Result"])
        let inputs: [WorkflowToolInputBinding] = [.init(name: "input", schema: .text, sourceNode: input, sourcePort: "output")]
        let outputs: [WorkflowNamedOutput] = [.init(name: "answer", nodeID: output, schema: .text)]
        let archiveBeforeName = try await store.workflowState().archive
        do {
            _ = try c.toolPublicationContext(expectedSelection: [output], expectedGraphID: before.id, expectedRevision: UUID())
            Issue.record("Changed revision was accepted")
        } catch { #expect((error as? WorkflowIssue)?.code == "workflow.language.tools.selectionChanged") }
        c.selectedGraphID = nil
        do {
            _ = try c.toolPublicationContext(expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
            Issue.record("Noneditable workflow was accepted")
        } catch { #expect((error as? WorkflowIssue)?.code == "workflow.language.tools.notEditable") }
        c.selectedGraphID = before.id; c.selectedNodeIDs = [output]
        for invalidName in ["", "  ", String(repeating: "x", count: 257), String(repeating: "字", count: 86)] {
            do {
                try await c.publishSelection(name: invalidName, registration: registration, inputs: inputs, outputs: outputs, expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
                Issue.record("Invalid selection name was published")
            } catch { #expect((error as? WorkflowIssue)?.code == "workflow.language.tools.invalidName") }
            #expect(c.graph == before && c.tools.isEmpty && c.selectedNodeIDs == [output])
            #expect(try await store.workflowState().archive == archiveBeforeName)
        }
        await #expect(throws: WorkflowIssue.self) {
            try await c.publishSelection(name: "Stale", registration: registration, inputs: inputs, outputs: outputs,
                                         expectedSelection: [], expectedGraphID: before.id, expectedRevision: before.revision)
        }
        #expect(c.graph == before && c.tools.isEmpty)
        c.beforeHistorySave = {
            do {
                _ = try c.toolPublicationContext(expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
                Issue.record("Concurrent publication was accepted during saving")
            } catch { #expect((error as? WorkflowIssue)?.code == "workflow.language.tools.saving") }
            throw WorkflowIssue("controlled publication failure")
        }
        do { try await c.publishSelection(name: "Tool", registration: registration, inputs: inputs, outputs: outputs, expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision); Issue.record("Expected save failure") }
        catch { #expect(error.localizedDescription.contains("controlled publication failure")) }
        #expect(c.graph == before && c.tools.isEmpty && !c.isSaving)
        #expect(try await store.workflowState().archive?.graphs == [before])
        c.beforeHistorySave = {}
        try await c.publishSelection(name: "Tool", registration: registration, inputs: inputs, outputs: outputs, expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
        let after = c.graph, tool = try #require(c.tools.first)
        #expect(tool.registration == registration)
        #expect(tool.graph.interface?.inputs.map(\.name) == ["input"])
        #expect(try await store.workflowState().archive?.tools == [tool])
        c.undo(); #expect(c.graph == before && c.tools.isEmpty)
        try await c.saveExplicitEdits()
        #expect(try await store.workflowState().archive?.tools == [])
        c.redo(); #expect(c.graph == after && c.tools == [tool])
        try await c.saveExplicitEdits(); try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive?.tools == [tool])
        #expect(await engine.requests.isEmpty)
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
                guard case .image(let image) = request.input else { Issue.record("Expected image request"); continue }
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

    private func fixture(textRevision: String = "fixture", release: @escaping @MainActor () async -> Void = {}, prepare: @escaping @MainActor () async -> Void = {}) async throws -> (URL, ProjectStore, WorkflowFixtureEngine, WorkflowController) {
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

    @Test func cancelledAfterPublicationRetainsOutputAndResumeDoesNotRegenerate() async throws {
        let release = WorkflowSubmitGate()
        let (_, store, engine, c) = try await fixture(release: { await release.wait() })
        c.addExample("text"); let target = try #require(c.graph?.nodes[1].id)
        let work = Task { await c.run(target: target, only: false) }
        for _ in 0..<2000 { if await release.entered { break }; try await Task.sleep(for: .milliseconds(1)) }
        #expect(await release.entered)
        #expect(c.services.activity.current?.phase == "releasing" && c.services.activity.current?.finished == false)
        await c.cancel(); await release.open(); await work.value
        #expect(c.runs.last?.status == .cancelled)
        #expect(c.runs.last?.steps.last?.outputs["output"]?.asset != nil)
        #expect(c.runs.last?.steps.last?.status == .completed)
        #expect(c.services.activity.current?.phase == "completed" && c.services.activity.current?.finished == true)
        #expect(await engine.requests.count == 1)
        await c.resume(runID: try #require(c.runs.last?.id))
        #expect(c.runs.last?.status == .completed)
        #expect(await engine.requests.count == 1)
        try await c.close(); try await store.close()
    }

    @Test func newBatchDoesNotInheritPreviousCancellation() async throws {
        let release = WorkflowSubmitGate()
        let (_, store, engine, c) = try await fixture(release: { await release.wait() })
        c.addExample("text")
        let graph = try #require(c.graph)
        let target = graph.nodes[1].id
        let work = Task { await c.run(target: target, only: false) }
        for _ in 0..<2000 {
            if await release.entered { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await release.entered)
        await c.cancel(); await release.open(); await work.value
        #expect(c.runs.last?.status == .cancelled)
        let batch = try await c.createBatchStage(selection: .through(target), pins: [], repetitions: 1,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        #expect(c.batchStages.last?.id == batch && c.runs.last?.status == .queued)
        #expect(await engine.requests.count == 1)
        try await c.close(); try await store.close()
    }

    @Test func runtimeObservationNeedsBothQueueAndReleaseAndExactRequest() async throws {
        let activity = WorkflowCallActivityState()
        let node = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        let id = UUID(), previous = UUID()
        activity.begin(.init(node: node, stepID: UUID(), inputs: [:]))
        activity.update(requestID: id)
        #expect(activity.current?.candidateIndex == nil)
        activity.observe(.init(activeRunID: previous, phase: nil, queuedRunIDs: [id], state: .generating), requestID: id)
        #expect(activity.current?.stage == "queued" && activity.current?.waitingForReleaseID == nil)
        activity.observe(.init(activeRunID: id, phase: nil, queuedRunIDs: [], state: .generating,
                               phaseCode: "loadingModel", lowMemoryMethod: .layered), requestID: id)
        #expect(activity.current?.stage == "loadingModel")
        let draining = WorkbenchRuntimeStatus(activeRunID: previous, phase: nil, queuedRunIDs: [id], state: .releasing)
        activity.observe(draining, requestID: id)
        #expect(activity.current?.stage == "waitingForRelease" && activity.current?.waitingForReleaseID == previous)
        activity.observe(.init(activeRunID: id, phase: nil, queuedRunIDs: [], state: .generating), requestID: id)
        activity.observeReasoning(true, requestID: id)
        #expect(activity.current?.stage == "reasoning" && activity.current?.waitingForReleaseID == nil)
        activity.observeReasoning(false, requestID: id)
        #expect(activity.current?.stage == "generating")
        activity.update(requestID: UUID(), phase: "preparing", message: .init("generatingCandidate", ["index":"2","count":"3"]))
        activity.observe(draining, requestID: id)
        activity.observeReasoning(true, requestID: id)
        #expect(activity.current?.stage == "preparing" && activity.current?.candidateIndex == 2 && activity.current?.candidateCount == 3)
        activity.end(phase: "failed")
        #expect(activity.current?.stage == "failed" && activity.current?.finished == true)
    }

    @Test(arguments: [false, true])
    func boundExportResumesFromDiskWithoutRepeatingInference(published: Bool) async throws {
        let (root, store, engine, c) = try await fixture()
        let directory = root.appendingPathComponent("A")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        c.setDestination(directory)
        c.addExample("text")
        let review = try #require(c.graph?.nodes.last?.id)
        c.addNode(operationID: "d.asset.export")
        let target = try #require(c.selectedNodeID)
        c.connect(source: review, sourcePort: "output", target: target, targetPort: "input")
        await c.run(target: target, only: false)
        let run = try #require(c.runs.last)
        let waiting = try #require(run.steps.last)
        try #require(waiting.node.id == review && waiting.status == .waiting)
        let approved = "Approved R06"
        await c.decide(stepID: waiting.id, accept: true, text: approved, candidateID: nil, acceptPartial: false)
        let input = try #require(c.runs.last?.steps.last?.outputs["output"]?.asset)

        // Let the real executor persist the binding. Lose the grant before publication in one
        // case, then block the next history write (failure or receipt) in both cases.
        c.beforeHistorySave = { [unowned c] in
            guard let step = c.runs.last?.steps.last, step.node.id == target, step.inputsBound == true else { return }
            guard step.status == .running else { throw WorkflowIssue("Interrupted export history write") }
            if !published { c.clearDestination() }
        }
        await c.resume(runID: run.id)
        try #require(c.hasPendingSaves)
        if published { try #require(c.runs.last?.steps.last?.status == .completed) }
        else { try #require(c.runs.last?.steps.last?.errorCode == "workflow.issue.exportGrantRequired") }
        let saved = try #require(try await store.workflowState().archive?.runs.last)
        let bound = try #require(saved.planCheckpoint?.records.last?.step)
        try #require(bound.node.id == target && bound.status == .running && bound.inputsBound == true)
        try #require(bound.inputs["input"] == .asset(input) && bound.outputs.isEmpty)
        let identity = try WorkflowDirectoryIdentity.read(directory)
        try #require(saved.planCheckpoint?.exportDirectoryIdentity == identity)
        try #require(await engine.requests.count == 1)
        try await c.prepareForClose(discardEdits: true)
        c.deactivateAfterClose()
        try await store.close()

        let name = try #require(bound.node.parameters["fileName"]?.string)
        let bundle = directory.appendingPathComponent(name + "-" + bound.id.uuidString + ".dexport")
        func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        func fingerprints() throws -> [AssetFileFingerprint] {
            let members = ["receipt.json", "recipe.json", "1.txt"].map { bundle.appendingPathComponent($0) }
            return try ([bundle] + members).map { file in
                var info = stat()
                try #require(lstat(file.path, &info) == 0)
                return AssetFileFingerprint(info)
            }
        }
        try #require(try files() == (published ? [bundle.lastPathComponent] : []))
        var existing = published ? try fingerprints() : nil
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let recovered = WorkflowController(services: WorkflowServices(store: reopened, session: session) { _, _ in
            throw WorkflowIssue("Export recovery must not acquire a model")
        })
        await recovered.load()
        let interrupted = try #require(recovered.runs.last)
        try #require(interrupted.status == .interrupted && recovered.retryableExportStep(in: interrupted) == bound.id)
        recovered.setDestination(directory)
        await recovered.resume(runID: run.id)
        if !published {
            try #require(recovered.runs.last?.status == .failed && recovered.errorCode == "workflow.issue.verifyExportDestination")
            try #require(try files().isEmpty)
            await recovered.resume(runID: run.id, confirmingExport: bound.id)
            let paused = try #require(recovered.runs.last)
            try #require(paused.planCheckpoint?.state == .paused && paused.steps.last?.status == .completed)
            #expect(recovered.retryableExportStep(in: paused) == nil)
            existing = try fingerprints()
            await recovered.resume(runID: run.id, confirmingExport: bound.id)
            #expect(recovered.runs.last == paused)
            await recovered.resume(runID: run.id)
        }
        let finished = try #require(recovered.runs.last)
        try #require(finished.status == .completed && finished.id == run.id)
        #expect(finished.steps.dropLast() == saved.steps.dropLast())
        #expect(finished.steps.last?.inputs == bound.inputs)
        try #require(try files() == [bundle.lastPathComponent])
        let receipt = try JSONDecoder().decode(WorkflowExportReceipt.self, from: Data(contentsOf: bundle.appendingPathComponent("receipt.json")))
        #expect(receipt.id == bound.id && finished.steps.last?.outputs["output"] == .receipt(receipt))
        #expect(try Data(contentsOf: bundle.appendingPathComponent("1.txt")) == Data(approved.utf8))
        if let existing { #expect(try fingerprints() == existing) }
        #expect(try await reopened.workflowState().archive?.runs == [finished])
        #expect(await engine.requests.count == 1)
        try await recovered.close(); try await reopened.close()
    }

    @Test func r5CancelledExportCannotEnterPublication() async throws {
        let (root, store, engine, controller) = try await fixture()
        let directory = root.appendingPathComponent("Output")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        controller.setDestination(directory)
        let node = try #require(controller.registry.operation("d.value.export")).definition.makeNode()
        let service = controller.services
        try service.beginPlan()
        // Cancellation can arrive between admission and the export operation's child task.
        await service.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await service.export(.data(.text("cancelled")),
                context: .init(node: node, stepID: UUID(), inputs: [:]))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(await engine.requests.isEmpty)
        service.clearPlanBindings()
        try await controller.close(); try await store.close()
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
            #expect(WorkflowIssue.presentation(for: error)?.code == "workflow.issue.verifyExportDestination")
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
                throw WorkflowIssue("Export-only run must not acquire a model")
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

    @Test func interruptedExportNeedsOriginalDirectoryAndSpecificRetry() async throws {
        let (root, store, engine, controller) = try await fixture()
        let a = root.appendingPathComponent("before"), b = root.appendingPathComponent("other")
        for url in [a, b] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        controller.addBlankGraph()
        controller.addNode(operationID: "d.value.input")
        let input = try #require(controller.graph?.nodes.first?.id)
        controller.setDataConfiguration(nodeID: input, value: .init(value: .text("sample")))
        controller.addNode(operationID: "d.value.export")
        let export = try #require(controller.graph?.nodes.last)
        controller.connect(source: input, sourcePort: "output", target: export.id, targetPort: "input")
        let plan = try WorkflowPlanCompiler(registry: controller.registry).compile(#require(controller.graph))
        let service = controller.services
        var checkpoint = WorkflowPlanCheckpoint(plan: plan)
        controller.setDestination(a)
        service.captureBindings(&checkpoint)
        #expect(checkpoint.exportDirectoryIdentity != nil)
        let step = UUID()
        func retry(_ confirmation: UUID?, legacy: Bool = false, bound: Bool = true) async throws -> WorkflowExportReceipt {
            var cp = checkpoint
            if legacy { cp.exportDirectoryIdentity = nil }
            try service.beginPlan(checkpoint: cp, confirmedExportStep: confirmation)
            defer { service.clearPlanBindings() }
            return try await service.export(.data(.text("sample")), context: .init(node: export, stepID: step, inputs: [:], recoveringBoundStep: bound))
        }
        await #expect(throws: WorkflowIssue.self) { _ = try await retry(UUID()) }
        controller.setDestination(b)
        await #expect(throws: WorkflowIssue.self) { _ = try await retry(step) }
        await #expect(throws: WorkflowIssue.self) { _ = try await retry(step, legacy: true, bound: false) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.path).isEmpty)
        controller.setDestination(a)
        let wrote = try await retry(step)
        #expect(try await retry(nil) == wrote)
        #expect(try await retry(step) == wrote)
        #expect(try FileManager.default.contentsOfDirectory(atPath: a.path).count == 1)
        #expect(await engine.requests.isEmpty)
        try await controller.close(); try await store.close()
    }
    @Test func retryPublishedExportChecksExistingBytes() async throws {
        let (root, store, _, c) = try await fixture()
        let id = UUID()
        func publish() async throws -> WorkflowExportReceipt {
            try await store.exportWorkflowDatum(.text("original"), format: "json", name: "retry", exportID: id, directory: root)
        }
        let first = try await publish()
        // Simulate a caller interrupted after publishing but before recording the receipt.
        let repeated = try await publish()
        #expect(first == repeated)
        let confirmed = try await store.exportWorkflowDatum(.text("original"), format: "json",
            name: "retry", exportID: id, directory: root, verifyOnly: true)
        #expect(confirmed == first)
        let b = root.appendingPathComponent("alternate")
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        await #expect(throws: WorkflowIssue.self) {
            _ = try await store.exportWorkflowDatum(.text("original"), format: "json", name: "retry", exportID: id, directory: b, verifyOnly: true)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.path).isEmpty)
        let bundles = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "dexport" }
        #expect(bundles.count == 1)
        let file = try #require(bundles.first).appendingPathComponent(try #require(first.names.first))
        let changed = Data("external".utf8)
        try changed.write(to: file)
        await #expect(throws: (any Error).self) { _ = try await publish() }
        #expect(try Data(contentsOf: file) == changed)
        try await c.close(); try await store.close()
    }

    @Test func stopDuringBatchAdmissionCancelsAllUndispatchedRecords() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text")
        let graph = try #require(c.graph)
        let batch = try await c.createBatchStage(selection: .through(graph.nodes[1].id), pins: [], repetitions: 2,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        // Enqueue stop on the main actor before the first capacity round-trip.
        withObservationTracking { _ = c.activeBatchID } onChange: {
            Task { @MainActor in await c.cancel() }
        }
        await c.runBatchStage(batch)
        let stage = try #require(c.batchStages.first(where: { $0.id == batch }))
        #expect(stage.state == .cancelled)
        #expect(stage.attempts.count == 2 && stage.attempts.allSatisfy { $0.state == .cancelled && $0.startedAt == nil })
        #expect(c.runs.count == 2 && c.runs.allSatisfy { $0.status == .cancelled && $0.planCheckpoint?.state == .cancelled })
        #expect(await engine.requests.isEmpty)
        let saved = try #require(try await store.workflowState().archive)
        #expect(saved.batchStages?.last == stage && saved.runs == c.runs)
        try await c.close(); try await store.close()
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

    @Test func queuedBatchChecksCurrentCapacityBeforeDispatch() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text")
        let graph = try #require(c.graph)
        let batch = try await c.createBatchStage(selection: .through(graph.nodes[1].id), pins: [], repetitions: 1,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        try await c.close()
        var archive = try #require(try await store.workflowState().archive)
        archive.graphs.append(WorkflowGraph(nodes: []))
        let size = try ProjectStore.workflowBytes(archive).count
        // Enough for the 4096 byte reserve and status change, not the first pending step.
        archive.graphs[archive.graphs.count - 1].name += String(repeating: "z", count: 32 * 1024 * 1024 - size - 4352)
        _ = try await store.saveWorkflow(graphs: archive.graphs, runs: archive.runs, expectedRevision: archive.revision)
        let loaded = WorkflowController(services: c.services)
        await loaded.load()
        try #require(loaded.batchStages.last?.attempts.first?.state == .queued)
        await loaded.runBatchStage(batch)
        #expect(loaded.errorCode == "project.failure.workflowSnapshotSizeLimit")
        #expect(loaded.batchStages.last?.attempts.first?.state == .queued)
        #expect(loaded.runs.last?.status == .queued && !loaded.hasPendingSaves)
        #expect(await engine.requests.isEmpty)
        try await loaded.close(); try await store.close()
    }

    @Test func runCapacityRejectsBeforeAppendingOrComputing() async throws {
        let (_, store, engine, initial) = try await fixture()
        let op = try #require(WorkflowRegistry.standard.operation("d.text.input"))
        let n = op.definition.makeNode()
        let g = WorkflowGraph(nodes: [n])
        let revision = try #require(try await store.workflowState().archive?.revision)
        var runs = (0..<(ProjectStorageBudget.workflowRuns - 1)).map { _ in WorkflowRun(graph: g, targetNodeID: n.id, status: .completed) }
        let below = try await store.saveWorkflow(graphs: [g], runs: runs, expectedRevision: revision)
        runs.append(WorkflowRun(graph: g, targetNodeID: n.id, status: .completed))
        let full = try await store.saveWorkflow(graphs: [g], runs: runs, expectedRevision: below.revision)
        let controller = WorkflowController(services: initial.services)
        await controller.load()
        try #require(controller.runs.count == ProjectStorageBudget.workflowRuns)
        try #require(controller.canEditCanvas && !controller.isRunning && !controller.isSaving)
        try #require(!controller.hasPendingSaves && controller.graph?.id == g.id)
        try #require(controller.graph?.revision == g.revision)
        let previousStages = controller.batchStages
        do {
            _ = try await controller.createBatchStage(selection: .through(n.id), pins: [], repetitions: 2,
                expectedGraphID: g.id, expectedRevision: g.revision)
            Issue.record("A full archive admitted another batch")
        } catch let issue as WorkflowIssue {
            #expect(issue.code == "workflow.issue.batchStartUnavailable")
        }
        #expect(controller.batchStages == previousStages && controller.runs.count == ProjectStorageBudget.workflowRuns)
        #expect(try await store.workflowState().archive?.revision == full.revision)
        await controller.run(target: n.id, only: false)
        #expect(controller.errorMessage != nil)
        #expect(controller.runs.count == ProjectStorageBudget.workflowRuns && !controller.hasPendingSaves)
        #expect(controller.runs.last?.id == full.runs.last?.id)
        #expect(await engine.requests.isEmpty)
        try await controller.close(); try await store.close()
    }

    @Test func onlyRetryIntentSurvivesInitialSaveFailure() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let target = try #require(c.graph?.nodes[1].id)
        await c.run(target: target, only: false)
        #expect(await engine.requests.count == 1)
        var fail = true
        c.beforeHistorySave = { if fail { throw WorkflowIssue("initial history unavailable") } }
        await c.run(target: target, only: true)
        #expect(c.runs.last?.status == .interrupted)
        #expect(c.runs.last?.planCheckpoint?.state == .interrupted)
        #expect(await engine.requests.count == 1)
        #expect(c.runs.last?.planCheckpoint?.records.last?.step.repeatRequested == true)
        fail = false; await c.save()
        await c.resume(runID: try #require(c.runs.last?.id))
        #expect(c.errorMessage == nil); #expect(await engine.requests.count == 2)
        try await c.close(); try await store.close()
    }

    @Test func olderRewriteRetainsTruncatedBytesWithoutPublishingAReplacement() async throws {
        let revision = try #require(try TextModelProfiles.registered().first).revision
        let (_, store, engine, c) = try await fixture(textRevision: revision)
        await engine.truncateText()
        c.addExample("text")
        let target = try #require(c.graph?.nodes.last?.id)
        await c.run(target: target, only: false)
        let step = try #require(c.runs.last?.steps.first { $0.node.operationID == "d.text.rewrite" })
        #expect(step.status == .failed && step.languageEnd?.cause == .length)
        #expect(step.outputs["output"] == nil && step.outputs["preview"] == nil)
        let raw = try #require(step.outputs["raw"]?.asset)
        #expect(await engine.requests.count == 1)
        try await c.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = try #require(try await reopened.workflowState().archive)
        #expect(restored.runs.last?.steps.first { $0.node.id == step.node.id } == step)
        let content = try await reopened.workflowLanguageContent(raw)
        #expect(content.rawText == "清晨的花园 👩🏽‍🎨 e\u{301}" && content.end?.cause == .length)
        try await reopened.close()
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

    @Test func editsAndGraphSwitchDuringSubmittedModelRunCreateCopyAndKeepOriginalSnapshot() async throws {
        let (_, store, engine, c) = try await fixture()
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        c.addExample("text"); let original = try #require(c.graph)
        let operation = Task { await c.run(target: original.nodes[1].id, only: false) }
        for _ in 0..<2000 {
            if await !engine.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let submitted = try #require(await engine.requests.first)
        c.setParameter(nodeID: original.nodes[0].id, key: "text", value: .text("new unsent input"))
        let copy = try #require(c.graph)
        #expect(copy.id != original.id)
        #expect(copy.nodes[0].parameters["text"] == .text("new unsent input"))
        c.addExample("template"); let other = try #require(c.graph)
        let active = try #require(c.activePresentationRun)
        #expect(active.graph.id == original.id && active.targetNodeID == original.nodes[1].id)
        #expect(c.canPausePresentation)
        #expect(c.revealRunForPresentation(active.id))
        #expect(c.graph?.id == original.id && c.bodyPath.isEmpty)
        c.selectedGraphID = other.id
        await gate.open(); await operation.value
        #expect(c.activePresentationRun == nil && !c.canPausePresentation)
        #expect(c.errorMessage == nil)
        #expect(c.graph == other)
        let run = try #require(c.runs.last)
        #expect(run.graph.id == original.id)
        #expect(run.graph.nodes[0].parameters["text"] == original.nodes[0].parameters["text"])
        #expect(await engine.requests == [submitted])
        #expect(c.graphs.first { $0.id == original.id }?.nodes[0].parameters["text"] == original.nodes[0].parameters["text"])
        #expect(c.graphs.first { $0.id == copy.id } == copy)
        try await c.close(); try await store.close()
    }

    @Test(arguments: [false, true])
    func cancellationPresentationWaitsForReleaseAndPreservesSaveFailure(failHistory: Bool) async throws {
        let release = WorkflowSubmitGate(), prepare = WorkflowSubmitGate()
        var pausePreparation = false
        let (_, store, engine, c) = try await fixture(release: { await release.wait() }, prepare: {
            if pausePreparation { await prepare.wait() }
        })
        let submit = WorkflowSubmitGate(); await engine.suspend(using: submit)
        c.addExample("text"); let target = try #require(c.graph?.nodes[1].id)
        c.beforeHistorySave = {
            if failHistory && c.runs.last?.status == .cancelled { throw WorkflowIssue("cancel history unavailable") }
        }
        let work = Task { await c.run(target: target, only: false) }
        for _ in 0..<2000 {
            if await submit.entered { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await submit.entered)
        let cancellation = Task { await c.cancel() }
        for _ in 0..<2000 {
            if c.runs.last?.status == .cancelling { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(c.runs.last?.status == .cancelling)
        await submit.open()
        for _ in 0..<2000 {
            if await release.entered { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await release.entered)
        #expect(c.isRunning)
        #expect(c.progressPresentation?.code != "cancelled")
        await release.open(); await cancellation.value; await work.value
        #expect(!c.isRunning)
        if failHistory {
            #expect(c.hasPendingSaves)
            #expect(c.runs.last?.status == .saving)
            #expect(c.errorMessage?.contains("cancel history unavailable") == true)
            #expect(c.progressPresentation?.code != "cancelled")
            c.beforeHistorySave = {}
            await c.save()
        } else {
            #expect(c.runs.last?.status == .cancelled)
            #expect(c.errorMessage == nil)
            #expect(c.progressPresentation?.code == "cancelled" && c.progressMessage.isEmpty)
            #expect(c.runs.last?.steps.last?.error == nil)
            let runID = try #require(c.runs.last?.id)
            pausePreparation = true
            let resuming = Task { await c.resume(runID: runID) }
            for _ in 0..<2000 {
                if await prepare.entered { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(await prepare.entered)
            await c.cancel() // No active backend yet; preparation still must observe cancellation.
            await prepare.open(); await resuming.value
            #expect(c.runs.last?.status == .cancelled)
            #expect(c.errorMessage == nil)
            #expect(c.progressPresentation?.code == "cancelled" && c.progressMessage.isEmpty)
            #expect(await engine.requests.count == 1)
            pausePreparation = false
            await c.resume(runID: runID)
            #expect(c.runs.last?.status == .completed)
            #expect(c.errorMessage == nil)
        }
        try await c.close(); try await store.close()
    }

    @Test func productionProjectSessionBridgePublishesSnapshotAndReturnsFreshDocument() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("M0-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "D.M0.Bridge." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let subject = ProjectSession(sessionFactory: { directory in
            let engine = WorkflowFixtureEngine(directory: directory)
            return WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
                validateTextModel: { .init(directory: $0, revision: "fixture") })
        }, settings: settings)
        let url = root.appendingPathComponent("bridge.dproject")
        await subject.createProject(at: url); await subject.createTextDocument(name: "原文")
        let original = try #require(subject.text?.editor.document.id)
        subject.editText("已发布中文 👩🏽‍🎨", documentID: original); try await #require(subject.text).flush()
        await subject.publishTextToWorkflow()
        let controller = try #require(subject.workflow)
        let ref = try #require(controller.graph?.nodes.last?.assetReference)
        subject.editText("聊天继续；不得改变流程快照", documentID: original); try await #require(subject.text).flush()
        #expect(try await controller.services.readText(ref) == "已发布中文 👩🏽‍🎨")
        #expect(controller.runs.isEmpty)
        await subject.returnWorkflowText(ref)
        #expect(subject.errorMessage == nil)
        #expect(subject.text?.editor.document.id != original)
        #expect(subject.text?.editor.document.text == "已发布中文 👩🏽‍🎨")
        #expect(await subject.requestClose())
        #expect(subject.workflow == nil)
        let before = controller.graphs; controller.addExample("text"); #expect(controller.graphs == before)
        await subject.openProject(at: url); await subject.openWorkflow()
        #expect(subject.workflow?.graphs == before)
        #expect(await subject.requestClose())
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

    @Test func failedDocumentRewriteRecordRetriesSavingWithoutRepeatingInferenceOrChangingOriginal() async throws {
        let (root, store, engine, _) = try await fixture()
        let failure = WorkflowSaveSwitch()
        let document = try TextDraftDocument(text: "原文 e\u{301}")
        let editor = ProjectTextController(document: document, engine: engine, backendID: "fixture.text",
            recordRewrite: { candidate in
                if failure.fails { throw WorkflowIssue("controlled unavailable output") }
                _ = try await store.publishWorkflowAsset(data: Data(candidate.replacement.utf8), mediaType: "text/plain",
                    name: "candidate", operationID: "d.text.rewrite", request: candidate.request,
                    details: try candidate.executionDetails(), assetID: candidate.runID)
            }, persist: { _, _ in })
        editor.select(.init(location: 0, length: document.text.utf16.count), documentID: document.id)
        editor.instruction = "Polish"; await editor.rewrite(using: .init(directory: root))
        #expect(editor.editor.document == document && !editor.canAccept)
        #expect(editor.editor.candidate != nil && editor.errorMessage != nil)
        failure.fails = false; try await editor.flush()
        #expect(editor.canAccept); #expect(await engine.requests.count == 1)
        editor.accept(); try await editor.flush()
        #expect(editor.editor.document.text != document.text)
        #expect(try await store.workflowState().archive?.assets.count == 1)
        editor.rebind(engine: engine, backendID: "fixture.rebound")
        editor.select(.init(location: 0, length: editor.editor.document.text.utf16.count), documentID: document.id)
        await editor.rewrite(using: .init(directory: root))
        let rebound = try #require(editor.editor.candidate)
        #expect(rebound.backendID == "fixture.rebound")
        let reboundRecord = try #require(try await store.workflowState().archive?.assets.first { $0.reference.assetID == rebound.runID })
        #expect(reboundRecord.metadata["backend"] == "fixture.rebound")
        editor.reject()
        try await store.close()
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
        for _ in 0..<2000 {
            if await !engine.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await engine.requests.count == 1)
        c.setParameter(nodeID: graph.nodes[0].id, key: "text", value: .text("A edited after submission"))
        let copy = try #require(c.graph)
        #expect(copy.id != graph.id)
        let switchProject = Task { await subject.openProject(at: bURL) }
        for _ in 0..<2000 {
            if subject.isChangingProject { break }
            try await Task.sleep(for: .milliseconds(1))
        }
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

    @Test(arguments: [false, true])
    func exportUsesThisDestinationAndThisCall(dataOnly: Bool) async throws {
        let (root, store, engine, c) = try await fixture()
        let first = root.appendingPathComponent("A"), next = root.appendingPathComponent("B")
        for directory in [first, next] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        if dataOnly {
            c.addBlankGraph(); c.addNode(operationID: "d.value.input")
            let input = try #require(c.graph?.nodes.first?.id)
            c.setDataConfiguration(nodeID: input, value: .init(value: .text("sample")))
            c.addNode(operationID: "d.value.export")
            c.connect(source: input, sourcePort: "output", target: try #require(c.graph?.nodes.last?.id), targetPort: "input")
        } else {
            let file = root.appendingPathComponent("source.png")
            try workflowFixturePNG().write(to: file)
            c.addExample("file")
            await c.importFile(file, nodeID: try #require(c.graph?.nodes.first?.id))
        }
        let target = try #require(c.graph?.nodes.last?.id)
        var receiptIDs = Set<UUID>()
        for directory in [first, next] {
            c.setDestination(directory)
            await c.run(target: target, only: false)
            let step = try #require(c.runs.last?.steps.last)
            #expect(c.runs.last?.status == .completed)
            guard case .receipt(let receipt)? = step.outputs["output"] else { Issue.record("missing receipt"); return }
            #expect(receipt.id == step.id)
            #expect(receiptIDs.insert(receipt.id).inserted)
            let exports = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "dexport" }
            #expect(exports.count == 1)
            let bundle = try #require(exports.first)
            let saved = try JSONDecoder().decode(WorkflowExportReceipt.self, from: Data(contentsOf: bundle.appendingPathComponent("receipt.json")))
            #expect(saved == receipt)
            #expect(saved.names.count == 2)
            for (name, digest) in zip(saved.names, saved.hashes) {
                let bytes = try Data(contentsOf: bundle.appendingPathComponent(name))
                #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == digest)
            }
        }
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let other = WorkflowController(services: WorkflowServices(store: reopened, session: session) { _, _ in throw WorkflowIssue("no model") })
        await other.load()
        let slice = try WorkflowScopePlanner.select(graph: #require(other.graph), selection: .through(target), tools: other.tools, registry: other.registry)
        let error = await other.previewIssue(in: slice, allowReuse: true)
        #expect(error?.code == "workflow.issue.exportGrantRequired")
        try await other.close(); try await reopened.close()
    }

    @Test func newRunRequiresFreshConfirmation() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("template")
        let target = try #require(c.graph?.nodes.last?.id)
        await c.run(target: target, only: false)
        let step = try #require(c.runs.last?.steps.last)
        await c.decide(stepID: step.id, accept: true, text: "approved", candidateID: nil, acceptPartial: false)
        await c.resume(runID: try #require(c.runs.last?.id))
        #expect(c.runs.last?.status == .completed)
        await c.run(target: target, only: false)
        #expect(c.runs.last?.status == .waiting)
        #expect(c.runs.last?.steps.last?.decision == nil)
        #expect(c.runs.last?.steps.last?.id != step.id)
        try await c.close(); try await store.close()
    }

    @Test(arguments: [false, true])
    func runningUpstreamKeepsDefaultChoiceEditable(scoped: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text")
        let graph = try #require(c.graph)
        let input = graph.nodes[0].id
        if scoped {
            await c.runScoped(.through(input), pins: [], expectedGraphID: graph.id, expectedRevision: graph.revision)
        } else { await c.run(target: input, only: false) }
        #expect(c.graph == graph)
        #expect(c.runs.last?.graph.nodes[1].parameters["modelID"] == .text("text:fixture"))
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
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
        c.moveNode(id: g.nodes[1].id, x: 400, y: 600); #expect(!c.isStale(step))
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
                checkpoint: { if case .beforeManifest = $0 { throw WorkflowIssue("simulated disk full") } })
        }
        #expect(try Data(contentsOf: store.rootURL.appendingPathComponent("project.json")) == oldBytes)
        #expect(await store.snapshot().assets.isEmpty)
        let result = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", name: "原文", operationID: "d.text.input", assetID: id)
        #expect(result.asset.id == id); #expect(try await store.workflowData(result.record.reference) == text)
        _ = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", name: "原文", operationID: "d.text.input", assetID: id)
        #expect(await store.snapshot().assets.count == 1); try await store.close()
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
            } catch let issue as WorkflowIssue {
                #expect(issue.code == "chat.issue.backupWorkflowUnavailable")
                #expect(issue.reason == state.readOnlyReason)
            }
            await #expect(throws: (any Error).self) { _ = try await reopened.saveWorkflow(graphs: [], runs: [], expectedRevision: UUID()) }
            let runtime = WorkbenchSession(engine: engine, backendID: "fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
            let readonly = WorkflowController(services: WorkflowServices(store: reopened, session: runtime,
                resolveModel: { _, _ in throw WorkflowIssue("Readonly must not run") }))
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

    @Test func sourceTwelveMigrationPreservesExactBackupAndCandidateSchemasRejected() async throws {
        let (_, store, _, _) = try await fixture(); var old = await store.snapshot(); try await store.close()
        old.schemaVersion = 12; let original = try JSONEncoder().encode(old)
        try original.write(to: store.rootURL.appendingPathComponent("project.json"))
        let migrated = try await ProjectStore.open(at: store.rootURL)
        #expect(await migrated.snapshot().schemaVersion == ProjectManifest.currentSchemaVersion)
        #expect(try Data(contentsOf: store.rootURL.appendingPathComponent("project.v12.backup.json")) == original)
        try await migrated.close()
        #expect(!ProjectManifest.readableSchemaVersions.contains(13)); #expect(!ProjectManifest.readableSchemaVersions.contains(14)); #expect(!ProjectManifest.readableSchemaVersions.contains(15))
    }

    @Test func stoppedBatchQueueKeepsWaitingParentAndRetriesOnlySaving() async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("fixed"))
        let human = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let graph = WorkflowGraph(nodes: [input, human], connections: [.init(sourceNode: input.id, targetNode: human.id)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(human.id), pins: [], repetitions: 2,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        c.beforeHistorySave = {
            if c.runs.first?.status == .waiting { c.pause() }
        }
        await c.runBatchStage(stage)
        try #require(c.batchStages[0].attempts.map(\.state) == [.waiting, .queued])
        let parent = c.runs[0], queued = c.runs[1]
        let gate = WorkflowSaveSwitch()
        c.beforeHistorySave = { if gate.fails { throw WorkflowIssue("stop queue save failed") } }
        await c.stopBatchQueue(stage)
        #expect(c.hasPendingSaves && c.batchStages[0].state == .cancelled)
        #expect(c.runs[0] == parent && c.runs[1].planCheckpoint?.records == queued.planCheckpoint?.records)
        await c.runBatchStage(stage); #expect(c.runs[0] == parent)
        await c.retryBatchSaving(stage); #expect(c.hasPendingSaves && c.batchStages[0].state == .cancelled)
        gate.fails = false; await c.retryBatchSaving(stage)
        #expect(!c.hasPendingSaves && c.errorMessage == nil)
        #expect(c.batchStages[0].attempts.map(\.state) == [.waiting, .cancelled])
        #expect(c.runs[0] == parent && c.runs[1].planCheckpoint?.batchSeeds == queued.planCheckpoint?.batchSeeds)
        #expect(await engine.requests.isEmpty)
        c.deactivateAfterClose()
        let reopened = WorkflowController(services: c.services); await reopened.load()
        #expect(reopened.batchStages[0].state == .cancelled && reopened.runs[0] == parent)
        #expect(reopened.runs[1].status == .cancelled)
        try await reopened.close(); try await store.close()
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
                throw WorkflowIssue("save-only downstream counterexample")
            }
        }
        await c.run(target: second.id, only: false)
        let failed = try #require(c.runs.last), id = failed.id
        #expect(failed.status == .saving); #expect(await engine.requests.count == 1)
        let firstCall = try #require(c.callRecords(runID: id).first { $0.step.node.id == first.id })
        gate.fails = false
        await c.retryRunSaving(runID: id)
        #expect(c.errorMessage == nil && c.runs.last?.planCheckpoint?.state == .paused)
        #expect(await engine.requests.count == 1)
        #expect(!c.callRecords(runID: id).contains { $0.step.node.id == second.id })
        #expect(c.callRecords(runID: id).first { $0.step.node.id == first.id } == firstCall)
        #expect(c.runs.last?.graph == failed.graph)
        c.deactivateAfterClose()
        let reopened = WorkflowController(services: c.services); await reopened.load()
        #expect(reopened.runs.last?.planCheckpoint?.state == .paused)
        #expect(await engine.requests.count == 1)
        await reopened.resume(runID: id)
        #expect(reopened.runs.last?.status == .completed && reopened.errorMessage == nil)
        #expect(await engine.requests.count == 2)
        #expect(reopened.callRecords(runID: id).first { $0.step.node.id == first.id } == firstCall)
        try await reopened.close(); try await store.close()
    }

    @Test func pausedStopSaveFailureKeepsTerminalIntentInsteadOfDerivingCompleted() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let target = try #require(c.graph?.nodes[1].id)
        await c.run(target: target, only: false)
        var archive = try #require(try await store.workflowState().archive)
        // Explicit boundary fixture: pause accepted after the final call completed.
        // Every record is complete, so derivedState would incorrectly erase Stop.
        archive.runs[0].planCheckpoint?.state = .paused; archive.runs[0].status = .waiting
        _ = try await store.saveWorkflow(graphs: archive.graphs, runs: archive.runs, expectedRevision: archive.revision)
        await c.load()
        let id = try #require(c.runs.first?.id), before = c.callRecords(runID: id)
        let gate = WorkflowSaveSwitch()
        c.beforeHistorySave = { if gate.fails { throw WorkflowIssue("paused stop save failed") } }
        await c.stopPausedRun(runID: id)
        #expect(c.pendingPausedStopRunID == id && c.hasPendingSaves)
        #expect(c.runs.first?.planCheckpoint?.state == .cancelled && c.runs.first?.status == .cancelled)
        await c.resume(runID: id) // Another legacy entry must not erase unsaved Stop.
        #expect(c.pendingPausedStopRunID == id && c.runs.first?.planCheckpoint?.state == .cancelled)
        await c.retryRunSaving(runID: id) // A second failure must keep the exact terminal intent.
        #expect(c.pendingPausedStopRunID == id && c.runs.first?.planCheckpoint?.state == .cancelled)
        #expect(c.callRecords(runID: id) == before); #expect(await engine.requests.count == 1)
        gate.fails = false; await c.retryRunSaving(runID: id)
        #expect(c.pendingPausedStopRunID == nil && !c.hasPendingSaves && c.errorMessage == nil)
        c.deactivateAfterClose()
        let reopened = WorkflowController(services: c.services); await reopened.load()
        #expect(reopened.runs.first?.planCheckpoint?.state == .cancelled && reopened.runs.first?.status == .cancelled)
        #expect(reopened.callRecords(runID: id) == before); #expect(await engine.requests.count == 1)
        try await reopened.close(); try await store.close()
    }

    @Test func deliveredResultHistoryFailureDoesNotRepeatInference() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let rewrite = try #require(c.graph?.nodes[1].id)
        var fail = true
        c.beforeHistorySave = {
            if fail && c.runs.last?.steps.last(where: { $0.node.operationID == "d.text.rewrite" })?.status == .completed { throw WorkflowIssue("history volume unavailable") }
        }
        await c.run(target: rewrite, only: false)
        #expect(c.runs.last?.status == .saving); #expect(c.runs.last?.steps.last?.status == .completed)
        #expect(await engine.requests.count == 1)
        fail = false; await c.save(); c.errorMessage = nil
        await c.resume(runID: try #require(c.runs.last?.id))
        #expect(c.errorMessage == nil); #expect(c.runs.last?.status == .completed)
        #expect(await engine.requests.count == 1)
        try await c.close(); try await store.close()
    }

    @Test func retryHistoryFailureRetainsOriginalSuccessfulCandidates() async throws {
        let (_, store, engine, c) = try await fixture(); await engine.failSecond()
        c.addExample("image"); let g = try #require(c.graph)
        await c.run(target: g.nodes[3].id, only: false)
        let waiting = try #require(c.runs.last?.steps.last)
        await c.decide(stepID: waiting.id, accept: true, text: "studio", candidateID: nil, acceptPartial: false)
        await c.resume(runID: try #require(c.runs.last?.id))
        let generated = try #require(c.runs.last?.steps.last)
        let original = try #require(generated.outputs["output"]?.candidates)
        #expect(original.filter { $0.asset != nil }.count == 2)
        var fail = true
        c.beforeHistorySave = { if fail { throw WorkflowIssue("retry manifest failure") } }
        await c.retryFailedCandidates(stepID: generated.id)
        #expect(c.runs.last?.steps.last?.outputs["output"]?.candidates == original)
        #expect(await engine.requests.count == 4)
        fail = false; await c.save(); c.errorMessage = nil
        let retryID = try #require(c.runs.last?.id)
        // Cold recovery after interruption, with a new upstream asset under the same configuration.
        let newer = try await store.publishWorkflowAsset(data: Data("different prompt v2".utf8), mediaType: "text/plain",
            name: "new confirmation", operationID: "d.text.confirm")
        var archive = try #require(try await store.workflowState().archive)
        let confirmNode = g.nodes[2]
        let newerStep = WorkflowStepRun(node: confirmNode, signature: try c.registry.signature(confirmNode.id, in: try #require(c.graph)),
            outputs: ["output": .asset(newer.record.reference)], status: .completed)
        archive.runs[archive.runs.count - 1].status = .interrupted
        archive.runs[archive.runs.count - 1].steps[0].status = .interrupted
        // The checkpoint is authoritative in v2; cold-process interruption must
        // update its matching projection as the production loader does.
        archive.runs[archive.runs.count - 1].planCheckpoint?.state = .interrupted
        archive.runs[archive.runs.count - 1].planCheckpoint?.records[0].step.status = .interrupted
        archive.runs.append(.init(graph: try #require(c.graph), targetNodeID: confirmNode.id, steps: [newerStep], status: .completed))
        _ = try await store.saveWorkflow(graphs: archive.graphs, runs: archive.runs, expectedRevision: archive.revision)
        c.deactivateAfterClose()
        let recovered = WorkflowController(services: c.services); await recovered.load()
        await recovered.resume(runID: retryID)
        #expect(recovered.errorMessage == nil)
        let request = try #require(await engine.requests.last)
        if case .image(let input) = request.input { #expect(input.prompt == "studio") }
        else { Issue.record("expected image retry") }
        let recoveredRun = try #require(recovered.runs.first { $0.id == retryID })
        let retried = try #require(recoveredRun.steps.last?.outputs["output"]?.candidates)
        #expect(await engine.requests.count == 5)
        #expect(retried[0].asset == original[0].asset && retried[2].asset == original[2].asset)
        #expect(retried.allSatisfy { $0.asset != nil })
        try await recovered.close(); try await store.close()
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

    @Test func displaySnapshotReusesLayoutAndTracksConfigurationAndNewHistory() async throws {
        let (_, store, _, c) = try await fixture(); c.addExample("template")
        let graph = try #require(c.graph)
        for node in graph.nodes { #expect(c.presentationStatus(for: node.id) == nil) }
        #expect(c.displayAnalysisCount == 0)
        await c.run(target: graph.nodes[3].id, only: false)
        func compare() {
            for node in graph.nodes {
                let display = c.presentationStatus(for: node.id)
                let step = c.latestStep(for: node.id)
                #expect(display?.status == step?.status)
                if let step { #expect(display?.stale == c.isStale(step)) }
            }
        }
        compare()
        let analyses = c.displayAnalysisCount, histories = c.displayHistoryCount
        let clock = ContinuousClock()
        let warm = clock.measure { for _ in 0..<100 { for node in graph.nodes { _ = c.presentationStatus(for: node.id) } } }
        let old = clock.measure { for _ in 0..<100 { for node in graph.nodes { if let step = c.latestStep(for: node.id) { _ = c.isStale(step) } } } }
        print("R15_GRAPH nodes=\(graph.nodes.count) queries=100 warm=\(warm) authoritative=\(old) analysis=\(c.displayAnalysisCount - analyses)")
        #expect(c.displayAnalysisCount == analyses && c.displayHistoryCount == histories)
        c.selectedNodeID = graph.nodes[1].id
        c.toggleCollapsed(graph.nodes[0].id); compare()
        c.undo(); compare(); c.redo(); compare()
        #expect(c.displayAnalysisCount == analyses)
        c.setParameter(nodeID: graph.nodes[0].id, key: "text", value: .text("changed")); compare()
        #expect(c.displayAnalysisCount == analyses + 1)
        c.undo(); compare()
        await c.run(target: graph.nodes[0].id, only: true); compare()
        #expect(c.presentationStatus(for: graph.nodes[3].id)?.stale == true)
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

    @Test func concurrentDecisionIsOneDurablePublicationAndCloseDisablesEdits() async throws {
        let (_, store, _, c) = try await fixture(); c.addExample("template")
        await c.run(target: try #require(c.graph?.nodes.last?.id), only: false)
        let waiting = try #require(c.runs.last?.steps.last)
        let before = await store.snapshot().assets.count
        let first = Task { await c.decide(stepID: waiting.id, accept: true, text: "one", candidateID: nil, acceptPartial: false) }
        await Task.yield()
        await c.decide(stepID: waiting.id, accept: false, text: nil, candidateID: nil, acceptPartial: false)
        await first.value
        let decision = try #require(c.runs.last?.steps.last?.decision)
        #expect(await store.snapshot().assets.count == before + (decision.accepted ? 1 : 0))
        try await c.close(); let graphs = c.graphs
        c.undo(); c.redo(); c.addExample("text")
        #expect(c.graphs == graphs); try await store.close()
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

    @Test func samePortContractTwoImplementationsPublishDistinctSourceAndRejectWithoutFallback() async throws {
        let (_, store, engine, c) = try await fixture()
        let parent = try await store.publishWorkflowAsset(data: Data("hello".utf8), mediaType: "text/plain",
            name: "input", operationID: "d.text.input").record.reference
        func implementation(_ id: String, maximum: Int) -> WorkflowOperation {
            WorkflowOperation(definition: .init(id: id, title: id, detail: "fixture",
                inputs: [.init("input", "text", kinds: [.text])], outputs: [.init("output", "text", kinds: [.text])]),
                execute: { context, services in
                    let input = try #require(context.inputs["input"]?.asset)
                    let value = try await services.readText(input)
                    guard value.count <= maximum else { throw WorkflowIssue("fixture capacity") }
                    return .outputs(["output": .asset(try await services.publishText(id + ":" + value, parents: [input], context: context))])
                })
        }
        let first = implementation("fixture.program.first", maximum: 4)
        let second = implementation("fixture.program.second", maximum: 10)
        let registry = try WorkflowRegistry(operations: [first, second])
        let chosen = try #require(registry.operation(second.definition.id))
        let input: [String: WorkflowValue] = ["input": .asset(parent)]
        let context = WorkflowExecutionContext(node: chosen.definition.makeNode(), stepID: UUID(), inputs: input)
        try registry.validateInputs(input, node: context.node, connectedPorts: ["input"])
        let result = try await chosen.execute(context, c.services)
        guard case .outputs(let outputs) = result else { Issue.record("Expected typed text output"); return }
        let output = try #require(outputs["output"]?.asset)
        #expect(try await c.services.readText(output) == "fixture.program.second:hello")
        let record = try #require(try await store.workflowState().archive?.assets.first { $0.reference == output })
        #expect(record.operationID == second.definition.id && record.parents == [parent])
        await #expect(throws: WorkflowIssue.self) {
            _ = try await first.execute(.init(node: first.definition.makeNode(), stepID: UUID(), inputs: input), c.services)
        }
        #expect(try await store.workflowState().archive?.assets.count == 2)
        #expect(await engine.requests.isEmpty); #expect(registry.operation("fixture.missing") == nil)
        try await store.close()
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


extension WorkflowLifecycleTests {
    @Test func perNodeModelsDoNotFollowCurrentDefaultAndReleaseAfterPreparationFailure() async throws {
        let (root, store, engine, old) = try await fixture()
        defer { _ = old }
        let session = WorkbenchSession(engine: engine, backendID: "image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "text")
        var released: [String] = [], resolved: [String] = []
        var defaultID = "text:B"
        let services = WorkflowServices(store: store, session: session, defaultIdentity: { _ in defaultID }) { kind, id in
            #expect(kind == .text); resolved.append(id)
            guard ["text:A", "text:B"].contains(id) else { throw WorkflowIssue("missing") }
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
        c.deleteSelected(); c.bindModel("text:B", to: other)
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

    @Test func sameModelSelectionSurvivesReopenThenSwitchesAndFollowsNewDefault() async throws {
        let (root, store, engine, c) = try await fixture()
        c.addExample("text")
        let node = try #require(c.graph?.nodes[1])
        let target = try #require(c.modelSelectionTarget(nodeID: node.id))
        let automatic = try #require(c.modelSelection(for: node))
        #expect(automatic.isAutomatic && automatic.identity == "text:fixture")
        let stale = WorkflowModelResolution(identity: automatic.identity, installation: ModelID(),
            source: automatic.source, blocker: nil)
        #expect(throws: WorkflowIssue.self) { _ = try c.validateAutomaticModel(stale, for: target) }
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

    @Test func legacyFixedModelCannotBeReplacedOrCleared() async throws {
        let (_, store, _, c) = try await fixture()
        c.modelChoices = [.init(id: "text:fixed", kind: .text, displayName: "Fixed")]
        c.addBlankGraph(name: "Fixed")
        c.addNode(operationID: "d.text.rewrite", modelID: "text:fixed")
        let fixed = try #require(c.modelSelectionTarget())
        #expect(!fixed.canChangeModel && !fixed.canFollowDefault)
        let original = c.graph
        #expect(throws: WorkflowIssue.self) { try fixed.validateSelection("text:other") }
        c.bindModel("text:other", to: fixed)
        c.followDefault(fixed)
        #expect(c.graph == original)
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
}

extension WorkflowLifecycleTests {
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
        await owner.closeProject(); #expect(owner.manifest == nil)
        let reopened = ProjectSession(sessionFactory: factory, settings: settings)
        await reopened.openProject(at: project); await reopened.openWorkflow()
        let c = try #require(reopened.workflow)
        c.selectedGraphID = c.graphs.first?.id
        await c.run(target: id, only: false)
        #expect(c.errorMessage == nil)
        #expect(await engine.requests.last?.model.revision == "A")
        #expect(c.modelChoices.contains { $0.id == "text:A" })
        #expect(c.modelChoices.contains { $0.id == "text:B" })
        await reopened.closeProject(); #expect(reopened.manifest == nil)
    }
}

extension WorkflowLifecycleTests {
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
        guard case .image(let request) = last.input else { Issue.record("Expected image request"); return }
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
        for _ in 0..<1000 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(1)) }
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
}

private actor WorkflowValidationControl {
    var armed = false
    let gate = WorkflowSubmitGate()
    func arm() { armed = true }
    func validate(_ url: URL) async -> ModelReference {
        if armed { await gate.wait() }
        return .init(directory: url, revision: url.lastPathComponent)
    }
}

extension WorkflowLifecycleTests {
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
        for _ in 0..<1000 { if await validation.gate.entered { break }; try await Task.sleep(for: .milliseconds(1)) }
        #expect(await validation.gate.entered)
        let close = Task { await owner.requestClose(decision: .wait) }
        for _ in 0..<1000 { if owner.isChangingProject { break }; try await Task.sleep(for: .milliseconds(1)) }
        #expect(owner.isChangingProject)
        await validation.gate.open(); await run.value
        #expect(await close.value)
        #expect(await engine.requests.map { $0.model.revision } == ["A", "B"])
        #expect(c.errorMessage == nil)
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
        await owner.closeProject()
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
            guard acquired == 1 else { throw WorkflowIssue("Model volume is unavailable on retry") }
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
        let service = WorkflowServices(store: store, session: session) { _, _ in throw WorkflowIssue("No model needed") }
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
        let service = WorkflowServices(store: store, session: session) { _, _ in throw WorkflowIssue("No model needed") }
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
                for _ in 0..<1000 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(1)) }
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
        c.moveNode(id: node.id, x: -150, y: -120)
        #expect(c.graph?.layout.first?.x == -150)
        #expect(c.graph?.layout.first?.y == -120)
        #expect(c.rootGraph?.revision == revision)
        c.undo(); #expect(c.graph?.layout.first?.x == 30)
        c.redo(); #expect(c.graph?.layout.first?.x == -150)
        try await c.setAssetTags(id: published.asset.id, tags: [" 灵感 ", "👩🏽‍🎨"])
        #expect(c.availableAssets.first?.tags == ["灵感", "👩🏽‍🎨"])
        #expect(try await c.preview(published.record.reference) == Data("原始素材 👩🏽‍🎨".utf8))
        await c.save(); try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(await reopened.snapshot().assets.first?.tags == ["灵感", "👩🏽‍🎨"])
        #expect(try await reopened.workflowState().archive?.graphs.last?.layout.first?.x == -150)
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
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
        c.externalOperationBusy = { true }
        let before = c.graphs; c.addNode(operationID: "d.text.input"); c.moveNode(id: node.id, x: 1, y: 2)
        #expect(c.graphs == before)
        #expect(await engine.requests.isEmpty)
        c.externalOperationBusy = { false }; try await c.close(); try await store.close()
    }
}

// D-LIMITED-REPAIR-20261011: production Store publication with a controlled
// return boundary; fixtures never open a user's project or execute a real model.
extension WorkflowLifecycleTests {
    private func waitForRepairGate(_ gate: WorkflowSubmitGate) async throws {
        for _ in 0..<2000 {
            if await gate.entered { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Publication did not reach its controlled boundary")
        throw WorkflowIssue("Timed out waiting for publication")
    }

    @Test(arguments: ["switch", "delete", "close", "cancel", "busy", "failure"])
    func textPublicationKeepsSavedAssetWhenTargetBecomesUnavailable(_ change: String) async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text")
        let target = try #require(c.canvasInsertionTarget())
        let gate = WorkflowSubmitGate()
        c.afterTextPublication = { await gate.wait(); if change == "failure" { throw WorkflowIssue("controlled handoff failure") } }
        let operation = Task { await c.publishText("immutable publication", origin: "repair-fixture", target: target) }
        try await waitForRepairGate(gate)
        let ref = try #require(try await store.workflowState().archive?.assets.last?.reference)
        switch change {
        case "switch": c.addExample("template")
        case "delete": c.undo()
        case "close": try await c.prepareForClose(); c.deactivateAfterClose()
        case "cancel": operation.cancel()
        case "busy": c.externalOperationBusy = { true }
        default: break
        }
        let before = c.graphs, selected = c.selectedNodeID
        await gate.open(); await operation.value
        #expect(c.graphs == before)
        #expect(c.selectedNodeID == selected)
        #expect(c.errorMessage?.contains("已保存") == true)
        #expect(try await store.workflowText(ref) == "immutable publication")
        // The publication never owns or releases this newer external reservation.
        if change == "busy" { #expect(c.externalOperationBusy()); c.externalOperationBusy = { false } }
        if change != "close" { try await c.saveExplicitEdits(); try await c.close() }
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowText(ref) == "immutable publication")
        #expect(try await reopened.workflowState().archive?.graphs == before)
        try await reopened.close()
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
        c.moveNode(id: node.id, x: 913, y: 417)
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

    @Test func textPublicationCancellationBeforeSavingAndStoreFailureDoNotCreateNodes() async throws {
        let (_, store, _, c) = try await fixture()
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; await c.publishText("cancelled", origin: "fixture") }
        await task.value
        #expect(c.graphs.isEmpty)
        #expect(try await store.workflowState().archive?.assets.isEmpty == true)
        try await store.close()
        await c.publishText("unavailable", origin: "fixture")
        #expect(c.graphs.isEmpty && c.errorMessage != nil)
        c.deactivateAfterClose()
    }

    @Test(arguments: ["busy", "closing", "closed", "invalid-selection"])
    func ordinaryCommandsRejectUnavailableStatesWithoutChangingHistoryOrSelection(_ state: String) async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text"); let g = try #require(c.graph)
        c.setParameter(nodeID: g.nodes[0].id, key: "text", value: .text("new")); c.undo()
        let before = c.graphs, selection = c.selectedNodeID
        let undo = c.canUndo, redo = c.canRedo
        let target = try #require(c.canvasInsertionTarget())
        switch state {
        case "busy": c.externalOperationBusy = { true }
        case "closing": try await c.prepareForClose()
        case "closed": try await c.close()
        default: c.selectedGraphID = UUID()
        }
        let pending = c.hasPendingSaves
        c.setParameter(nodeID: g.nodes[0].id, key: "text", value: .text("blocked"))
        c.setDataConfiguration(nodeID: g.nodes[0].id, value: .init(value: .text("blocked")))
        c.disconnect(try #require(g.connections.first?.id))
        c.connect(source: g.nodes[0].id, sourcePort: "output", target: g.nodes[1].id, targetPort: "input")
        c.toggleCollapsed(g.nodes[0].id); c.moveNode(id: g.nodes[0].id, x: 999, y: 999)
        c.moveNodes([.init(nodeID: g.nodes[0].id, x: 999, y: 999)], target: target)
        c.copySelected(); c.deleteSelected(); c.addNode(operationID: "d.text.input")
        c.addBlankGraph(); c.addExample("template"); c.addLanguageExample(.data)
        #expect(!c.deleteNode(id: g.nodes[0].id, target: target))
        c.undo(); c.redo()
        #expect(!c.canUndo && !c.canRedo && !c.canEditCanvas)
        #expect(c.graphs == before && c.selectedNodeID == selection && c.hasPendingSaves == pending)
        if state == "closed" { try await store.close(); return }
        c.externalOperationBusy = { false }; c.cancelClosing(); c.selectedGraphID = g.id
        #expect(c.canUndo == undo && c.canRedo == redo)
        c.redo(); #expect(c.graph?.nodes[0].parameters["text"] == .text("new"))
        try await c.close(); try await store.close()
    }

    @Test func runningOriginalForksOnlyForRealEditsAndHistoryNeverChangesIt() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let original = try #require(c.graph)
        c.creationText = { key, fallback in key == "workflow.graph.editableCopyTitle" ? "{title} · Editable copy" : fallback }
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        let execution = Task { await c.run(target: original.nodes[1].id, only: false) }
        try await waitForRepairGate(gate)
        let protected = try #require(c.rootGraph), submitted = await engine.requests
        #expect(c.canEditCanvas && !c.canUndo)
        c.undo(); #expect(c.graphs == [protected])
        c.setParameter(nodeID: original.nodes[0].id, key: "text", value: original.nodes[0].parameters["text"]!)
        c.disconnect(UUID()); #expect(c.graphs.count == 1)
        c.setParameter(nodeID: original.nodes[0].id, key: "text", value: .text("copy edit"))
        let copy = try #require(c.graph)
        #expect(copy.id != protected.id && c.graphs.count == 2)
        #expect(copy.name == protected.name + " · Editable copy")
        #expect(c.graphs.first { $0.id == protected.id } == protected)
        c.undo(); #expect(c.graphs == [protected] && c.graph?.id == protected.id)
        #expect(!c.canUndo && c.canRedo)
        c.redo(); #expect(c.graph == copy && c.graphs.count == 2)
        c.selectedGraphID = protected.id
        var stale = original.nodes[0]; stale.title = "stale original title"
        c.updateNode(stale, in: original.id)
        #expect(c.errorMessage?.contains("重试") == true)
        #expect(c.graph == copy)
        c.moveNode(id: original.nodes[0].id, x: 700, y: 500)
        #expect(c.graph?.id == copy.id && c.graphs.count == 2)
        #expect(c.graph?.nodes[0].parameters["text"] == .text("copy edit"))
        #expect(c.graphs.first { $0.id == protected.id } == protected)
        c.selectedGraphID = protected.id
        let target = try #require(c.canvasInsertionTarget()), beforeInsertion = c.graphs
        let draft = QuickDraft(id: "copy-admission", node: original.nodes[1])
        await #expect(throws: (any Error).self) { try await c.insertQuickSettings(draft, target: target) }
        #expect(c.graphs == beforeInsertion && c.selectedGraphID == copy.id)
        #expect(c.selectedNodeID == nil || c.graph?.nodes.contains { $0.id == c.selectedNodeID } == true)
        let copyTarget = try #require(c.canvasInsertionTarget())
        try await c.insertQuickSettings(draft, target: copyTarget)
        #expect(c.graph?.nodes.count == copy.nodes.count + 1)
        #expect(c.graphs.first { $0.id == protected.id } == protected)
        let deletion = try #require(c.canvasInsertionTarget())
        #expect(c.deleteNode(id: original.nodes[0].id, target: deletion))
        let afterDelete = c.graphs
        c.selectedGraphID = protected.id; c.selectedNodeID = original.nodes[0].id
        let staleDeletion = try #require(c.canvasInsertionTarget())
        #expect(!c.deleteNode(id: original.nodes[0].id, target: staleDeletion))
        #expect(c.graphs == afterDelete && c.selectedGraphID == copy.id && c.selectedNodeID == nil)
        c.selectedGraphID = protected.id; c.selectedNodeID = original.nodes[0].id
        c.setParameter(nodeID: original.nodes[0].id, key: "text", value: .text("stale"))
        #expect(c.graphs == afterDelete && c.selectedNodeID == nil)
        c.externalOperationBusy = { true }; let blocked = c.graphs
        c.setParameter(nodeID: original.nodes[0].id, key: "text", value: .text("blocked")); c.undo()
        #expect(c.graphs == blocked); c.externalOperationBusy = { false }
        await gate.open(); await execution.value
        #expect(await engine.requests == submitted)
        let final = c.graphs
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive?.graphs == final)
        try await reopened.close()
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
}

extension WorkflowLifecycleTests {
    @Test(arguments: [false, true])
    func sessionPublicationCannotReachAReplacementProject(closeOnly: Bool) async throws {
        let (root, unused, engine, _) = try await fixture(); try await unused.close()
        let suite = "D.Repair.Publication." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let subject = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        }, settings: settings)
        let a = root.appendingPathComponent("A.dproject"), b = root.appendingPathComponent("B.dproject")
        let other = try await ProjectStore.create(at: b, name: "B"); try await other.close()
        await subject.createProject(at: a); await subject.createTextDocument(name: "source")
        let document = try #require(subject.text?.editor.document.id)
        subject.editText("source snapshot", documentID: document); try await #require(subject.text).flush(); await subject.openWorkflow()
        let c = try #require(subject.workflow), target = try #require(c.canvasInsertionTarget())
        let gate = WorkflowSubmitGate(); c.afterTextPublication = { await gate.wait() }
        let operation = Task { await subject.publishTextToWorkflow(target: target, controller: c) }
        try await waitForRepairGate(gate)
        let ref = try #require(try await c.services.store.workflowState().archive?.assets.last?.reference)
        #expect(await subject.requestClose())
        if !closeOnly { await subject.openProject(at: b); await subject.createTextDocument(name: "B draft"); await subject.openWorkflow() }
        let next = subject.workflow, graphs = subject.workflow?.graphs, draft = subject.text?.editor.document
        await gate.open(); await operation.value
        #expect(subject.workflow === next && subject.workflow?.graphs == graphs)
        #expect(subject.text?.editor.document == draft)
        if !closeOnly {
            let before = try await next?.services.store.workflowState().archive?.assets
            // A queued native callback carrying the old controller must fail before saving into B.
            await subject.publishTextToWorkflow(target: target, controller: c)
            #expect(try await next?.services.store.workflowState().archive?.assets == before)
            #expect(await subject.requestClose())
        }
        let reopened = try await ProjectStore.open(at: a)
        #expect(try await reopened.workflowText(ref) == "source snapshot")
        #expect(try await reopened.workflowState().archive?.graphs.isEmpty == true)
        try await reopened.close()
    }

    @Test func publicationHistorySaveFailureRetainsAssetAndRetryDoesNotRepublish() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text")
        c.beforeHistorySave = { throw WorkflowIssue("controlled history write failure") }
        await c.publishText("saved independently", origin: "fixture")
        let ref = try #require(c.graph?.nodes.last?.assetReference)
        #expect(c.hasPendingSaves && c.errorMessage?.contains("已保存") == true)
        #expect(try await store.workflowText(ref) == "saved independently")
        let count = try await store.workflowState().archive?.assets.count
        c.beforeHistorySave = {}; try await c.saveExplicitEdits()
        #expect(try await store.workflowState().archive?.assets.count == count)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive?.graphs.last?.nodes.last?.assetReference == ref)
        try await reopened.close()
    }
}


extension WorkflowLifecycleTests {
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
            c.moveNode(id: control.id, x: 300, y: 700)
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
}


extension WorkflowLifecycleTests {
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
            c.moveNode(id: inner.id, x: 43, y: 87)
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
        c.deleteSelected()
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
            c.deleteSelected() // A real target invalidation, not a rejected cross-model edit.
        }
        #expect(throws: WorkflowIssue.self) { try owner.checkWorkflowModelRegistration(target: target, controller: c) }
        let graphBefore = c.graph
        await probe.gate.open(); await registration.value
        #expect(c.graph == graphBefore)
        #expect(c.errorMessage?.contains("模型已登记，但节点未绑定") == true)
        if startRun { #expect(c.errorMessage?.contains("正在运行或保存") == true) }
        #expect(owner.explicitModelChoices.contains { $0.id == "text:pending-registered" })
        await executionGate.open(); await execution?.value
        #expect(await owner.requestClose())
        #expect(throws: WorkflowIssue.self) { try owner.checkWorkflowModelRegistration(target: target, controller: c) }
    }
}

private actor A2DirectoryValidationProbe {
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
    @MainActor private final class ImageRepairProbe {
        var selected: ModelID?
        var executable: UUID?
        var modelAvailable = true
        var resolutions = 0
        var releases = 0
        var cancelOnProgress = false
        var failSaveOnProgress = false
    }

    @MainActor private struct ImageRepairFixture: Sendable {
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

    private func imageRepairFixture(count: Int, resolveGate: WorkflowSubmitGate? = nil) async throws -> ImageRepairFixture {
        let (root, source, engine, original) = try await fixture()
        try await original.close()
        let destination = try await ProjectStore.create(at: root.appendingPathComponent("image-recovery.dproject"), name: "image recovery")
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {},
            validateModel: { _ in }, imageCapability: .scalableKlein4B).borrowed(artifactStore: source)
        let probe = ImageRepairProbe()
        let service = WorkflowServices(store: destination, session: session,
            installationBookmark: { _ in probe.selected }) { kind, identity in
            probe.resolutions += 1
            #expect(kind == .image && identity == "image:frozen")
            if let resolveGate { await resolveGate.wait() }
            guard probe.modelAvailable else { throw WorkflowIssue("controlled image model unavailable") }
            return .init(identity: identity, reference: .init(directory: root, revision: "fixture", installationID: probe.executable),
                backendID: "fixture.image", installationID: probe.selected,
                imageRecipe: .klein(capability: .scalableKlein4B), release: { probe.releases += 1 })
        }
        let c = WorkflowController(services: service); await c.load()
        c.addBlankGraph(name: "Image repair")
        c.addNode(operationID: "d.image.generate")
        let node = try #require(c.selectedNodeID)
        c.setParameter(nodeID: node, key: "modelID", value: .text("image:frozen"))
        c.setParameter(nodeID: node, key: "promptText", value: .text("frozen image prompt"))
        c.setParameter(nodeID: node, key: "count", value: .integer(count))
        return .init(root: root, source: source, destination: destination, engine: engine, controller: c, probe: probe, nodeID: node)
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
                throw WorkflowIssue("save-only \(failurePoint) history failure")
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

    @Test func candidateAndExecutionRecordPersistTogetherBeforeNextCandidateAndColdResume() async throws {
        let f = try await imageRepairFixture(count: 2), c = f.controller
        await f.engine.enableExecutionRecords()
        let history = c.services.candidatesChanged
        var inspectedIntermediate = false
        c.services.candidatesChanged = { stepID, items in
            try await history(stepID, items)
            if !inspectedIntermediate, items.first?.asset != nil {
                inspectedIntermediate = true
                let saved = try #require(try await f.destination.workflowState().archive?.runs.last?.planCheckpoint?.records.first { $0.step.id == stepID })
                #expect(saved.step.outputs["output"]?.candidates.first?.asset == items.first?.asset)
                let record = try #require(saved.step.executionRecords?.first)
                #expect(record.requestID == items.first?.attemptID && record.decision == .allowOnce)
                #expect(await f.engine.requests.count == 1)
                throw CancellationError()
            }
        }
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last), first = try #require(run.steps.last?.executionRecords?.first)
        let candidate = try #require(run.steps.last?.outputs["output"]?.candidates.first)
        #expect(inspectedIntermediate && candidate.asset != nil)
        try await c.close(); try await f.destination.close()
        let coldStore = try await ProjectStore.open(at: f.destination.rootURL)
        let session = WorkbenchSession(engine: f.engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in }, imageCapability: .scalableKlein4B).borrowed(artifactStore: f.source)
        let services = WorkflowServices(store: coldStore, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: f.root, revision: "fixture"), backendID: "fixture.image", imageRecipe: .klein(capability: .scalableKlein4B))
        }
        let cold = WorkflowController(services: services); await cold.load()
        await cold.resume(runID: run.id)
        #expect(cold.runs.last?.status == .completed)
        #expect(await f.engine.requests.count == 2)
        let final = try #require(cold.runs.last?.steps.last)
        #expect(final.outputs["output"]?.candidates.first == candidate)
        #expect(final.executionRecords?.count == 2 && final.executionRecords?.first == first)
        try await cold.close(); try await coldStore.close(); try await f.source.close()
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
        guard case .image(let imageRequest) = frozenRequest.input else { throw WorkflowIssue("Expected frozen image request") }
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

    @Test func quickImagePendingRetrySavePreservesFrozenParentsAndColdPNGWithoutModel() async throws {
        let f = try await imageRepairFixture(count: 1)
        defer { try? f.restoreDestination() }
        try await f.controller.close()
        let parent = try await f.destination.publishWorkflowAsset(data: Data("Quick frozen parent prompt".utf8),
            mediaType: "text/plain", name: "Prompt parent", operationID: "d.text.input").record.reference
        let quick = QuickGenerationController(store: f.destination) { f.controller.services }
        await quick.load(); quick.select(operationID: "d.image.generate", modelID: "image:frozen")
        let draftID = try #require(quick.draft?.id)
        quick.setInput("prompt", value: .asset(parent), draftID: draftID)
        try await quick.flush()
        await f.engine.configure(action: { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) })
        try #require(quick.canStart)
        quick.start(); await quick.waitForCompletion()
        let failedRun = try #require(quick.state.runs.last)
        let pending = try #require(failedRun.candidates.first)
        let bytes = try f.backendPNG(attemptID: pending.attemptID)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let request = try #require(await f.engine.requests.first)
        #expect(failedRun.status == .failed && failedRun.draft.inputs["prompt"] == .asset(parent))
        #expect(quick.pendingSaveRunID == failedRun.id && f.controller.services.hasPendingSaves)
        #expect(f.controller.services.retainedCandidates(stepID: failedRun.id) == failedRun.candidates)
        #expect(pending.asset == nil && pending.error != nil && request.id == pending.attemptID)
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        f.probe.modelAvailable = false
        do { try await quick.prepareForTermination(); Issue.record("Quick pending result must block close") } catch {}
        await quick.retrySave()
        #expect(quick.pendingSaveRunID == failedRun.id && f.controller.services.hasPendingSaves)
        #expect(f.probe.resolutions == 1)
        #expect(await f.engine.requests.count == 1)
        // Changing the editable draft cannot change the already-submitted parents or prompt.
        quick.setInput("prompt", value: .data(.text("Different current draft prompt")), draftID: draftID)
        try f.restoreDestination(); await f.engine.configure()
        await quick.retrySave()
        let savedRun = try #require(quick.state.runs.last)
        let saved = try #require(savedRun.candidates.first)
        let ref = try #require(saved.asset)
        #expect(savedRun.id == failedRun.id && savedRun.draft == failedRun.draft)
        #expect(savedRun.status == .completed && savedRun.issue == nil)
        #expect(saved.id == pending.id && saved.attemptID == pending.attemptID)
        #expect(quick.pendingSaveRunID == nil && !f.controller.services.hasPendingSaves && quick.saveIssue == nil && quick.error == nil)
        #expect(ref.sha256 == hash)
        #expect(try await f.destination.workflowData(ref) == bytes)
        let liveRecord = try #require(try await f.destination.workflowState().archive?.assets.first { $0.reference == ref })
        #expect(liveRecord.parents == [parent] && liveRecord.stepID == pending.attemptID)
        #expect(liveRecord.request == request && liveRecord.operationID == failedRun.draft.node.operationID)
        if case .image(let input) = request.input { #expect(input.prompt == "Quick frozen parent prompt") }
        else { Issue.record("Quick did not submit an image request") }
        await quick.retrySave()
        #expect(quick.state.runs.count == 1 && quick.state.runs.last?.candidates == [saved])
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(await f.engine.requests.count == 1)
        #expect(await f.destination.snapshot().assets.count == 2)
        #expect(await f.source.snapshot().assets.isEmpty)
        try await quick.prepareForTermination(); try await f.destination.close()
        let reopened = try await ProjectStore.open(at: f.destination.rootURL)
        #expect(try await reopened.workflowData(ref) == bytes)
        let coldRecord = try #require(try await reopened.workflowState().archive?.assets.first { $0.reference == ref })
        let coldAsset = try #require(await reopened.snapshot().assets.first { $0.id == ref.assetID })
        #expect(coldRecord == liveRecord && coldAsset.metadata.imageContentSHA256 == hash)
        let restored = QuickGenerationController(store: reopened) { throw WorkflowIssue("Cold saved-result inspection must not acquire a model") }
        await restored.load()
        #expect(restored.state.runs.last == savedRun && restored.pendingSaveRunID == nil)
        await restored.retrySave(); try await restored.prepareForTermination()
        #expect(await reopened.snapshot().assets.count == 2 && f.probe.resolutions == 1)
        #expect(await f.engine.requests.count == 1)
        try await reopened.close(); try await f.source.close()
    }

    @Test func cancelledLazyImageResolutionReleasesLateLeaseOnceWithoutSubmitting() async throws {
        let gate = WorkflowSubmitGate()
        let f = try await imageRepairFixture(count: 1, resolveGate: gate); let c = f.controller
        let execution = Task { await c.run(target: f.nodeID, only: false) }
        do {
            try await waitForRepairGate(gate)
            #expect(f.probe.resolutions == 1 && f.probe.releases == 0)
            await c.cancel()
            #expect(f.probe.releases == 0 && c.isRunning)
            #expect(await f.engine.requests.isEmpty)
            await gate.open(); await execution.value
        } catch {
            await gate.open(); await execution.value
            try? await c.close(); try? await f.destination.close(); try? await f.source.close()
            throw error
        }
        #expect(c.runs.last?.status == .cancelled && c.runs.last?.steps.last?.status == .cancelled)
        #expect(c.errorMessage == nil && !c.isRunning && !c.hasPendingSaves)
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(await f.engine.requests.isEmpty)
        #expect(await f.destination.snapshot().assets.isEmpty)
        #expect(await f.source.snapshot().assets.isEmpty)
        await c.services.finish(); await c.services.finish()
        #expect(f.probe.releases == 1)
        try await c.close(); try await f.destination.close(); try await f.source.close()
    }

    @Test func imagePendingAfterEarlierFailurePublishesBeforeUnavailableRetryModel() async throws {
        let f = try await imageRepairFixture(count: 3); let c = f.controller
        defer { try? f.restoreDestination() }
        await f.engine.configure(action: {
            let submitted = await f.engine.requests.count
            if submitted == 1 { throw WorkflowIssue("ordinary earlier candidate failure") }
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
        if case .image(let input) = lastRequest.input { #expect(input.prompt == "frozen image prompt" && input.seed == 44) }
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

    @Test func imagePendingRecoveryRejectsDifferentCallInputsRunNodeAndClosedTargets() async throws {
        let f = try await imageRepairFixture(count: 1); let c = f.controller
        defer { try? f.restoreDestination() }
        await f.engine.configure(action: { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) })
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last); let record = try #require(run.planCheckpoint?.records.last)
        let items = try #require(c.services.retainedCandidates(stepID: record.step.id))
        try f.restoreDestination(); await f.engine.configure(); f.probe.modelAvailable = false
        let before = try Data(contentsOf: f.destination.rootURL.appendingPathComponent("project.json"))
        c.addBlankGraph(name: "Wrong selected workflow")
        await c.resume(runID: run.id)
        #expect(c.services.hasPendingSaves && c.errorMessage?.contains("当前流程已变化") == true)
        #expect(try Data(contentsOf: f.destination.rootURL.appendingPathComponent("project.json")) == before)
        // Exercise the service boundary too: a copied candidate UUID is insufficient.
        let history = c.services.candidatesChanged; c.services.candidatesChanged = { _, _ in }
        var wrongNode = record.step.node; wrongNode.id = UUID()
        let wrongInputs: [String: WorkflowValue] = ["prompt": .data(.text("changed frozen prompt"))]
        let contexts: [WorkflowExecutionContext] = [
            .init(node: record.step.node, stepID: UUID(), inputs: record.step.inputs, retryCandidates: items, address: record.address, graphID: run.graph.id),
            .init(node: record.step.node, stepID: record.step.id, inputs: wrongInputs, retryCandidates: items, address: record.address, graphID: run.graph.id),
            .init(node: wrongNode, stepID: record.step.id, inputs: record.step.inputs, retryCandidates: items, address: record.address, graphID: run.graph.id),
            .init(node: record.step.node, stepID: record.step.id, inputs: record.step.inputs, retryCandidates: items,
                address: .init(runID: UUID(), path: record.address.path), graphID: run.graph.id)
        ]
        for context in contexts {
            try c.services.beginPlan()
            do { _ = try await c.services.executeCall(context); Issue.record("Wrong recovery owner accepted") } catch {}
            #expect(c.services.hasPendingSaves && f.probe.resolutions == 1)
            #expect(await f.destination.snapshot().assets.isEmpty)
        }
        c.services.candidatesChanged = history
        c.selectedGraphID = run.graph.id
        await c.resume(runID: run.id)
        #expect(c.runs.last?.status == .completed && !c.hasPendingSaves)
        try await c.close()
        let savedBytes = try Data(contentsOf: f.destination.rootURL.appendingPathComponent("project.json"))
        await c.resume(runID: run.id)
        #expect(try Data(contentsOf: f.destination.rootURL.appendingPathComponent("project.json")) == savedBytes)
        #expect(await f.engine.requests.count == 1 && f.probe.resolutions == 1)
        try await f.destination.close(); try await f.source.close()
    }

    @Test(arguments: [false, true])
    func imagePendingRecoveryNeverWritesClosedOrReplacedProject(closeStore: Bool) async throws {
        let f = try await imageRepairFixture(count: 1); let c = f.controller
        defer { try? f.restoreDestination() }
        await f.engine.configure(action: { try FileManager.default.moveItem(at: f.destination.rootURL, to: f.moved) })
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last)
        await f.engine.configure(); f.probe.modelAvailable = false
        if closeStore {
            try f.restoreDestination(); try await f.destination.close()
            let bytes = try Data(contentsOf: f.destination.rootURL.appendingPathComponent("project.json"))
            await c.resume(runID: run.id)
            #expect(c.services.hasPendingSaves && f.probe.resolutions == 1)
            #expect(try Data(contentsOf: f.destination.rootURL.appendingPathComponent("project.json")) == bytes)
            c.deactivateAfterClose() // Fixture cleanup only; pending is intentionally not recovered into a new session.
        } else {
            // A distinct project occupies the same pathname while the original FD is live.
            let other = try await ProjectStore.create(at: f.destination.rootURL, name: "Other project")
            let otherID = await other.snapshot().id
            let bytes = try Data(contentsOf: other.rootURL.appendingPathComponent("project.json"))
            await c.resume(runID: run.id)
            #expect(c.services.hasPendingSaves && f.probe.resolutions == 1)
            #expect(await other.snapshot().assets.isEmpty && otherID != c.projectID)
            #expect(try Data(contentsOf: other.rootURL.appendingPathComponent("project.json")) == bytes)
            try await other.close()
            try FileManager.default.moveItem(at: other.rootURL, to: f.root.appendingPathComponent("other-preserved.dproject"))
            try f.restoreDestination()
            await c.resume(runID: run.id)
            #expect(c.runs.last?.status == .completed && !c.hasPendingSaves)
            try await c.close(); try await f.destination.close()
        }
        #expect(await f.engine.requests.count == 1)
        #expect(await f.source.snapshot().assets.isEmpty)
        try await f.source.close()
    }

    @Test func r53CollectedRecipeExecutesFrozenImageAndRejectsSwaps() async throws {
        let f = try await imageRepairFixture(count: 1)
        let c = f.controller
        let selected = ModelID(), executable = UUID()
        f.probe.selected = selected
        f.probe.executable = executable
        let q = QuickGenerationController(store: f.destination) { c.services }
        await q.load()
        q.select(operationID: "d.image.generate", modelID: "image:frozen")
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("Bridge, at dusk"), draftID: id)
        q.setParameter("seed", value: .text("730"), draftID: id)
        q.setAttempts(2, draftID: id)
        q.start(); await q.waitForCompletion()
        let run = try #require(q.state.runs.last)
        let ref = try #require(run.candidates.first?.asset)
        q.setParameter("promptText", value: .text("Unrelated later draft"), draftID: id)
        try await q.flush()
        await c.initializeAssetCollection()
        let source = await f.destination.snapshot()
        let request = WorkflowController.CollectionTarget(instanceID: source.effectiveInstanceID, name: source.name,
            sourceInstanceID: source.effectiveInstanceID, source: ref, sourceRunID: run.id)
        let original = c.graphs
        guard case .saved = await c.collectResult(request, from: f.destination, isCurrent: { true }) else {
            Issue.record("Missing saved result"); return
        }
        let target = try #require(c.canvasInsertionTarget())
        func resolve(_ current: Bool = true) async throws -> WorkflowGraph {
            try await c.collectedQuickWorkflow(for: ref, from: f.destination, target: target, isCurrent: { current })
        }
        await #expect(throws: QuickRecipeFailure.targetChanged) { try await resolve(false) }
        f.probe.selected = ModelID()
        await #expect(throws: QuickRecipeFailure.installationChanged) { try await resolve() }
        f.probe.selected = selected
        f.probe.executable = UUID()
        await #expect(throws: QuickRecipeFailure.installationChanged) { try await resolve() }
        f.probe.executable = executable
        let recipe = try await resolve()
        #expect(c.graphs == original && recipe.connections.count == 3)
        #expect(recipe.nodes.map(\.operationID) == ["d.text.input", "d.image.generate", "d.value.candidates", "d.asset.preview"])
        #expect(recipe.nodes[0].parameters["text"] == .text("Bridge, at dusk"))
        #expect(recipe.nodes[1].parameters == run.draft.node.parameters)
        #expect(recipe.nodes[1].parameters["seed"] == .text("731"))
        #expect(await f.engine.requests.count == 2)
        let newID = try await c.addCollectedQuickWorkflow(for: ref, from: f.destination, target: target, isCurrent: { true })
        #expect(c.graph?.id == newID)
        await #expect(throws: QuickRecipeFailure.targetChanged) { try await resolve() }
        let saved = try #require(try await f.destination.workflowState().archive?.graphs.first(where: { $0.id == newID }))
        #expect(saved.nodes[1].recipeInstallation?.selected == selected.rawValue)
        #expect(saved.nodes[1].recipeInstallation?.executable == executable)
        await c.run(target: saved.nodes[3].id, only: false)
        #expect(c.runs.last?.status == .completed)
        let requests = await f.engine.requests
        try #require(requests.count == 3)
        #expect(requests[1].input == requests[2].input)
        #expect(requests[1].model == requests[2].model)
        let generated = await f.destination.snapshot()
        #expect(generated.assets.last?.name == "Bridge")
        f.probe.selected = ModelID()
        await c.run(target: saved.nodes[3].id, only: false)
        #expect(await f.engine.requests.count == 3)
        #expect(c.isCollected(.asset(ref)))
        try await c.close()
        try await f.destination.close()
        try await f.source.close()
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
        #expect(flow.nodes[1].parameters == p && flow.nodes[2].parameters["kind"] == .text(kind.rawValue))
        #expect(flow.connections.last?.sourcePort == "output")
        node.parameters.removeValue(forKey: key)
        #expect(throws: QuickRecipeFailure.incompleteParameters) { try graph(node) }
        #expect(await engine.requests.isEmpty)
        try await c.close()
        try await store.close()
    }

    @Test func r53CrossProjectRecipeHonorsCollectionAndSaveRetry() async throws {
        let f = try await imageRepairFixture(count: 1)
        let selected = ModelID(), executable = UUID()
        f.probe.selected = selected; f.probe.executable = executable
        let q = QuickGenerationController(store: f.destination) { f.controller.services }
        await q.load()
        q.select(operationID: "d.image.generate", modelID: "image:frozen")
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("Moon garden"), draftID: id)
        q.start(); await q.waitForCompletion(); try await q.flush()
        let run = try #require(q.state.runs.last)
        let ref = try #require(run.candidates.first?.asset)
        let work = WorkbenchSession(engine: f.engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, imageCapability: .scalableKlein4B)
        let service = WorkflowServices(store: f.source, session: work, installationBookmark: { _ in selected }) { _, identity in
            .init(identity: identity, reference: .init(directory: f.root, revision: "fixture", installationID: executable),
                  backendID: "fixture.image", installationID: selected, imageRecipe: .klein(capability: .scalableKlein4B))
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
        c.beforeHistorySave = { throw WorkflowIssue("Controlled recipe save failure") }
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

    @Test func r53NewImageUsesFrozenPromptAtFirstPublication() async throws {
        let f = try await imageRepairFixture(count: 1)
        try await f.controller.close()
        let q = QuickGenerationController(store: f.destination) { f.controller.services }
        await q.load()
        q.select(operationID: "d.image.generate", modelID: "image:frozen")
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("  Moon/light: garden，later words"), draftID: id)
        q.start(); await q.waitForCompletion()
        let result = try #require(q.state.runs.last?.candidates.first?.asset)
        q.setParameter("promptText", value: .text("newer draft"), draftID: id)
        let snapshot = try await f.destination.assetMetadataSnapshot(id: result.assetID, reference: result)
        var named = snapshot.asset
        named.name = "Garden 1"
        #expect(GeneratedAssetName.title(prompt: "  ，", project: "Garden", existing: [named]) == "Garden 2")
        #expect(GeneratedAssetName.stem("a/b:cd；more") == "abcd")
        #expect(GeneratedAssetName.stem(String(repeating: "风", count: 25)).count == 24)
        #expect(snapshot.asset.name == "Moonlight garden")
        try await f.destination.close()
        try await f.source.close()
    }

    @Test func quickImageBatchResetsEachInputSaveAndRejectsPreviousCallbacks() async throws {
        let f = try await imageRepairFixture(count: 1)
        try await f.controller.close()
        let service = f.controller.services
        weak var owner: QuickGenerationController?
        var saving: [UUID] = []
        var serviceAttempts = 0
        let q = QuickGenerationController(store: f.destination, ownsAdmittedBatch: {
            // Just before each input record is appended and flushed.
            guard let owner, let id = owner.activeRunID else { return false }
            saving.append(id)
            #expect(owner.executionSnapshot == nil && owner.progressPresentation?.code == "quick.savingInputs")
            #expect(owner.error == nil && owner.errorCode == nil)
            return true
        }) {
            let current = try #require(owner)
            serviceAttempts += 1
            // The first service freezes the installation before any input is saved.
            // Return a real factory error, not a failed test assertion about a missing run.
            if serviceAttempts == 1 {
                #expect(current.state.runs.isEmpty && saving.isEmpty && current.activeRunID == nil)
                throw WorkflowIssue("controlled first image failure")
            }
            let run = try #require(current.state.runs.last)
            #expect(run.attemptIndex == serviceAttempts)
            #expect(current.activeRunID == run.id && saving.last == run.id)
            let first = try #require(current.state.runs.first)
            #expect(first.status == .failed && first.issue != nil)
            #expect(!current.requestStop(for: first.id))
            if run.attemptIndex == 3 {
                // Still wired to image two, before executeCall installs the new callbacks.
                service.progressEvent(.init("phase.running"))
            }
            #expect(current.progressPresentation?.code == "quick.savingInputs" && current.error == nil)
            return service
        }
        owner = q
        await q.load()
        q.select(operationID: "d.image.generate", modelID: "image:frozen")
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("batch"), draftID: id)
        q.setAttempts(3, draftID: id)
        q.start(); await q.waitForCompletion()
        #expect(serviceAttempts == 3 && Set(saving).count == 3)
        #expect(q.state.runs.map(\.id) == saving)
        #expect(q.state.runs.map(\.status) == [.failed, .completed, .completed])
        #expect(q.error == nil && q.state.runs.first?.issue != nil)
        let last = try #require(q.state.runs.last)
        try #require(last.candidates.first?.asset != nil)
        try await service.candidatesChanged(last.id, [])
        #expect(q.state.runs.last == last)
        #expect(await f.engine.requests.count == 2)
        #expect(f.probe.releases == 2)
        try await f.destination.close(); try await f.source.close()
    }

    @Test func quickStopDuringReleaseKeepsThePublishedResultAndSkipsRemainingAttempts() async throws {
        let release = WorkflowSubmitGate()
        let (_, store, engine, controller) = try await fixture(release: { await release.wait() })
        try await controller.close()
        let q = QuickGenerationController(store: store) { controller.services }
        await q.load()
        q.select(operationID: "d.model.language", modelID: "text:fixture")
        let draft = try #require(q.draft?.id)
        q.setParameter("task", value: .text("release"), draftID: draft)
        q.setAttempts(3, draftID: draft)
        q.start()
        try await waitForRepairGate(release)
        let id = try #require(q.activeRunID)
        #expect(q.executionSnapshot?.phase == "releasing")
        #expect(q.requestStop(for: id))
        #expect(!q.requestStop(for: id))
        await Task.yield()
        #expect(q.isRunning && q.isCancelling && !q.canStart)
        #expect(q.executionSnapshot?.phase == "releasing" && q.executionSnapshot?.finished == false)
        await release.open(); await q.waitForCompletion()
        #expect(q.state.runs.map(\.id) == [id])
        #expect(q.state.runs.first?.outputs.values.contains { $0.asset != nil } == true)
        #expect(await engine.requests.count == 1)
        #expect(!q.isRunning && !q.isCancelling)
        try await store.close()
    }

    @Test func quickPressureStopsFrozenImageBatch() async throws {
        let f = try await imageRepairFixture(count: 1)
        try await f.controller.close()
        let q = QuickGenerationController(store: f.destination) { f.controller.services }
        await q.load()
        q.select(operationID: "d.image.generate", modelID: "image:frozen")
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("frozen image"), draftID: id)
        q.setAttempts(3, draftID: id)
        try await q.flush()
        await f.engine.configure(action: {
            let i = await f.engine.requests.count
            let snapshot = try #require(q.executionSnapshot)
            #expect(snapshot.candidateIndex == i && snapshot.candidateCount == 3)
            if i == 2 { await f.engine.configure(failure: .memoryPressureStopped) }
        })
        q.start()
        await q.waitForCompletion()
        #expect(await f.engine.requests.count == 2)
        #expect(q.state.runs.map(\.status) == [.completed, .failed])
        #expect(q.executionSnapshot?.stage == "failed")
        #expect(await f.destination.snapshot().assets.count == 1)
        #expect(f.probe.releases == 2)
        try await f.destination.close()
        try await f.source.close()
    }

    @Test(arguments: [InferenceFailure.inputIntegrityChanged("controlled image input integrity"),
                      .resourceCleanupUnconfirmed("controlled image cleanup uncertainty"),
                      .memoryPressureStopped], [false, true])
    func imageAuthoritativeFailuresReachControllerHistory(failure: InferenceFailure, cancel: Bool) async throws {
        let f = try await imageRepairFixture(count: 3); let c = f.controller
        await f.engine.configure(action: { if cancel { await c.cancel() } }, failure: failure)
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last)
        let presented = try #require(c.presentationStep(nodeID: f.nodeID, runID: run.id))
        let candidate = try #require(presented.outputs["output"]?.candidates.first)
        #expect(run.status == .failed && presented.status == .failed)
        #expect(presented.error == failure.localizedDescription && candidate.error == failure.localizedDescription)
        #expect(c.errorMessage == failure.localizedDescription)
        #expect(await f.engine.requests.count == 1, "Authoritative failure stops the remaining candidates")
        #expect(f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(await f.destination.snapshot().assets.isEmpty)
        let durable = try #require(try await f.destination.workflowState().archive?.runs.last?.steps.last)
        #expect(durable.error == presented.error && durable.outputs == presented.outputs)
        try await c.close(); try await f.destination.close(); try await f.source.close()
    }

    @Test(arguments: [false, true])
    func imageLaterCancellationCannotEraseSeriousCandidateHistory(cleanup: Bool) async throws {
        let f = try await imageRepairFixture(count: 3); let c = f.controller
        let failure: InferenceFailure = cleanup ? .resourceCleanupUnconfirmed("later image cleanup uncertainty")
            : .inputIntegrityChanged("later image integrity failure")
        await f.engine.configure(action: {
            if await f.engine.requests.count == 2 { await f.engine.configure(failure: failure) }
        })
        let history = c.services.candidatesChanged
        c.services.candidatesChanged = { stepID, items in
            try await history(stepID, items)
            // Cancellation arrives after the serious candidate has reached its consumer.
            if items.contains(where: { $0.error == failure.localizedDescription }) { await c.cancel() }
        }
        await c.run(target: f.nodeID, only: false)
        let step = try #require(c.runs.last?.steps.last)
        let items = try #require(step.outputs["output"]?.candidates)
        #expect(c.runs.last?.status == .failed && step.status == .failed)
        #expect(step.error == failure.localizedDescription && c.errorMessage == failure.localizedDescription)
        #expect(items[0].asset != nil && items[1].error == failure.localizedDescription && items[2].asset == nil)
        #expect(await f.engine.requests.count == 2)
        #expect(await f.destination.snapshot().assets.count == 1)
        #expect(f.probe.releases == 1)
        try await c.close(); try await f.destination.close(); try await f.source.close()
    }

    @Test(arguments: ["success", "failure", "cancel"])
    func ordinaryImageOutcomesKeepExistingControllerSemantics(mode: String) async throws {
        let f = try await imageRepairFixture(count: 1); let c = f.controller
        if mode == "failure" {
            await f.engine.configure(action: { throw WorkflowIssue("ordinary image fixture failure") })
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
    @Test(arguments: [false, true])
    func auditSeriousImageFailureSurvivesOneHistorySaveFailure(cleanup: Bool) async throws {
        let f = try await imageRepairFixture(count: 1)
        let c = f.controller
        let once = WorkflowSaveSwitch()
        let failure: InferenceFailure = cleanup
            ? .resourceCleanupUnconfirmed("audit serious cleanup")
            : .inputIntegrityChanged("audit serious integrity")
        await f.engine.configure(action: {
            c.beforeHistorySave = {
                if once.fails {
                    once.fails = false
                    throw WorkflowIssue("audit one history write failure")
                }
            }
        }, failure: failure)
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last)
        let step = try #require(run.steps.last)
        print("HANDOFF_PROBE initial cleanup=\(cleanup) run=\(run.status) step=\(step.status) stepError=\(String(describing: step.error)) displayed=\(String(describing: c.errorMessage)) requests=\(await f.engine.requests.count)")
        #expect(!once.fails)
        #expect(await f.engine.requests.count == 1)
        #expect(step.outputs["output"]?.candidates.first?.error == failure.localizedDescription)
        #expect(step.status == .failed)
        #expect(step.error == failure.localizedDescription)
        #expect(c.errorMessage?.contains(failure.localizedDescription) == true)
        c.beforeHistorySave = {}
        await f.engine.configure()
        await c.resume(runID: run.id)
        let after = try #require(c.runs.last)
        print("HANDOFF_PROBE resumed cleanup=\(cleanup) run=\(after.status) stepError=\(String(describing: after.steps.last?.error)) requests=\(await f.engine.requests.count) assets=\(await f.destination.snapshot().assets.count)")
        #expect(await f.engine.requests.count == 1, "Saving the error must not generate a replacement image")
        #expect(after.status == .failed)
        #expect(after.steps.last?.error == failure.localizedDescription)
        #expect(await f.destination.snapshot().assets.isEmpty)
        try await c.close()
        try await f.destination.close()
        try await f.source.close()
    }
}


extension WorkflowLifecycleTests {
    @Test(arguments: [false, true], [0, 1, 2, 3])
    func seriousImageHistoryRecoverySavesFailureWithoutComputing(cleanup: Bool, scenario: Int) async throws {
        let finalRecord = scenario & 1 != 0, cancel = scenario & 2 != 0
        let f = try await imageRepairFixture(count: 1), c = f.controller
        let failure: InferenceFailure = cleanup ? .resourceCleanupUnconfirmed("DHA cleanup") : .inputIntegrityChanged("DHA integrity")
        let originalGraph = try #require(c.graph)
        await f.engine.configure(action: {
            if cancel { await c.cancel() }
            c.beforeHistorySave = {
                if !finalRecord || c.runs.last?.steps.last?.status == .failed { throw ProjectStoreError.io("DHA initial history write", presentationCode: "project.failure.systemError", arguments: ["systemCode": "28"]) }
            }
        }, failure: failure)
        await c.run(target: f.nodeID, only: false)
        let run = try #require(c.runs.last), step = try #require(run.steps.last)
        let checkpoint = try #require(run.planCheckpoint), candidate = try #require(step.outputs["output"]?.candidates.first)
        #expect(run.status == .saving && checkpoint.state == .saving && step.status == .failed)
        #expect(step.error == failure.localizedDescription && candidate.error == failure.localizedDescription)
        #expect(c.errorMessage?.hasPrefix(failure.localizedDescription) == true)
        #expect(checkpoint.error?.contains("DHA initial history write") == true)
        #expect(checkpoint.saveErrorCode == "project.failure.systemError")
        #expect(checkpoint.saveErrorArguments?["systemCode"] == "28")
        let coldCheckpoint = try JSONDecoder().decode(WorkflowPlanCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        #expect(coldCheckpoint == checkpoint)
        #expect(c.errorMessage?.contains("计算结果仍保留") == false)
        #expect(c.hasPendingSaves && !c.isRunning)
        #expect(run.graph == originalGraph && run.targetNodeID == f.nodeID && c.graphs == [originalGraph])
        #expect(checkpoint.records.last?.address.runID == run.id)
        #expect(await f.engine.requests.count == 1 && f.probe.resolutions == 1 && f.probe.releases == 1)
        let request = try #require(await f.engine.requests.first)
        #expect(request.id == candidate.attemptID)
        f.probe.modelAvailable = false
        // The first retry write and the final state write must both preserve the
        // failed computation; neither may turn into a model acquisition.
        for failFinalWrite in [false, true] {
            c.beforeHistorySave = {
                if !failFinalWrite || c.runs.last?.status == .failed { throw WorkflowIssue("DHA repeated history write", code: "workflow.status.pendingSave") }
            }
            await c.resume(runID: run.id)
            let retry = try #require(c.runs.last)
            #expect(retry.id == run.id && retry.status == .saving && retry.steps == run.steps)
            #expect(retry.planCheckpoint?.error?.hasPrefix(failure.localizedDescription) == true)
            #expect(retry.planCheckpoint?.error?.contains("DHA repeated history write") == true)
            #expect(c.errorMessage == retry.planCheckpoint?.error && c.hasPendingSaves)
            #expect(c.errorCode == (cleanup ? "workflow.failure.resourceCleanupUnconfirmed" : "workflow.failure.inputIntegrityChanged"))
            #expect(c.saveErrorCode == "workflow.status.pendingSave")
            #expect(await f.engine.requests == [request] && f.probe.resolutions == 1)
        }
        c.beforeHistorySave = {}
        await c.resume(runID: run.id)
        let saved = try #require(c.runs.last)
        #expect(saved.id == run.id && saved.targetNodeID == run.targetNodeID && saved.graph == run.graph)
        #expect(saved.status == .failed && saved.steps == run.steps)
        #expect(saved.planCheckpoint?.runID == checkpoint.runID && saved.planCheckpoint?.records == checkpoint.records)
        #expect(saved.planCheckpoint?.error?.hasPrefix(failure.localizedDescription) == true)
        #expect(saved.planCheckpoint?.error?.contains("DHA repeated history write") == true)
        #expect(c.errorMessage == saved.planCheckpoint?.error && c.progressPresentation?.code == "failureRecordSaved")
        #expect(!c.hasPendingSaves && !c.isRunning)
        #expect(await f.engine.requests == [request] && f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(await f.destination.snapshot().assets.isEmpty)
        // A separate explicit retry remains available and uses a new attempt.
        f.probe.modelAvailable = true; await f.engine.configure()
        await c.retryFailedCandidates(stepID: step.id)
        let retried = try #require(c.runs.last), newCandidate = try #require(retried.steps.last?.outputs["output"]?.candidates.first)
        #expect(retried.id != saved.id && retried.status == .completed)
        #expect(newCandidate.id == candidate.id && newCandidate.attemptID != candidate.attemptID && newCandidate.asset != nil)
        #expect(await f.engine.requests.count == 2 && f.probe.resolutions == 2 && f.probe.releases == 2)
        #expect(c.runs.first { $0.id == run.id } == saved)
        try await c.close(); try await f.destination.close()
        let cold = try await ProjectStore.open(at: f.destination.rootURL)
        #expect(try await cold.workflowState().archive?.runs.first { $0.id == saved.id } == saved)
        #expect(try await cold.workflowState().archive?.runs.last == retried)
        try await cold.close(); try await f.source.close()
    }
}


extension WorkflowLifecycleTests {
    @Test(arguments: [false, true])
    func nestedSeriousImageHistoryRecoverySettlesParentWithoutComputing(cleanup: Bool) async throws {
        let f = try await imageRepairFixture(count: 1), c = f.controller
        var body = try #require(c.graph)
        body.interface = .init()
        let tool = WorkflowToolDefinition(name: "DHA nested image", graph: body)
        var invoke = try #require(c.registry.operation("d.control.invoke")).definition.makeNode()
        invoke.control = .invoke(.init(id: tool.id, version: tool.version, digest: try WorkflowPlanCompiler.digest(tool)))
        let graph = WorkflowGraph(nodes: [invoke])
        let archive = try #require(try await f.destination.workflowState().archive)
        _ = try await f.destination.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision, tools: [tool])
        await c.load()
        let failure: InferenceFailure = cleanup ? .resourceCleanupUnconfirmed("DHA nested cleanup") : .inputIntegrityChanged("DHA nested integrity")
        await f.engine.configure(action: {
            c.beforeHistorySave = { throw WorkflowIssue("DHA nested history write") }
        }, failure: failure)
        await c.run(target: invoke.id, only: false)
        let saving = try #require(c.runs.last), checkpoint = try #require(saving.planCheckpoint)
        #expect(saving.status == .saving && checkpoint.records.count == 2)
        #expect(checkpoint.records.allSatisfy { $0.step.status == .failed && $0.step.error == failure.localizedDescription })
        let image = try #require(checkpoint.records.first { $0.step.node.id == f.nodeID })
        let candidate = try #require(image.step.outputs["output"]?.candidates.first)
        #expect(candidate.error == failure.localizedDescription && image.address.path.count > 1)
        #expect(checkpoint.records.allSatisfy { $0.address.runID == saving.id })
        c.beforeHistorySave = {}; f.probe.modelAvailable = false
        await c.resume(runID: saving.id)
        let saved = try #require(c.runs.last)
        #expect(saved.status == .failed && saved.id == saving.id && saved.targetNodeID == invoke.id)
        #expect(saved.planCheckpoint?.records == checkpoint.records && saved.planCheckpoint?.error == checkpoint.error)
        #expect(c.errorMessage?.hasPrefix(failure.localizedDescription) == true && !c.hasPendingSaves)
        #expect(await f.engine.requests.count == 1 && f.probe.resolutions == 1 && f.probe.releases == 1)
        #expect(await f.destination.snapshot().assets.isEmpty)
        try await c.close(); try await f.destination.close()
        let cold = try await ProjectStore.open(at: f.destination.rootURL)
        #expect(try await cold.workflowState().archive?.runs.last == saved)
        try await cold.close(); try await f.source.close()
    }
}


extension WorkflowLifecycleTests {
    @Test(arguments: [WorkflowBatchSeedStrategy.fixed, .automatic])
    func batchSeedsPersistBeforeDispatchAndColdRecovery(strategy: WorkflowBatchSeedStrategy) async throws {
        let (_, store, engine, c) = try await fixture()
        var generate = try #require(c.registry.operation("d.image.generate")).definition.makeNode()
        generate.parameters["promptText"] = .text("synthetic seed fixture")
        generate.parameters["count"] = .integer(1)
        generate.parameters["seed"] = .text("18446744073709551615")
        var gate = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        gate.dataConfiguration = .init(schema: .text)
        let list = try #require(c.registry.operation("d.value.candidates")).definition.makeNode()
        var laterList = list; laterList.id = UUID()
        let after = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        var later = generate; later.id = UUID()
        let graph = WorkflowGraph(nodes: [generate, list, gate, later, laterList, after], connections: [
            .init(sourceNode: generate.id, targetNode: list.id), .init(sourceNode: list.id, targetNode: gate.id), .init(sourceNode: gate.id, targetNode: later.id, targetPort: "prompt"), .init(sourceNode: later.id, targetNode: laterList.id), .init(sourceNode: laterList.id, targetNode: after.id)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        var allocations = 0
        c.batchSeedSource = { allocations += 1; return UInt64.max }
        let stage = try await c.createBatchStage(selection: .through(after.id), pins: [], repetitions: 2,
            expectedGraphID: graph.id, expectedRevision: graph.revision, seedStrategy: strategy)
        let allocated = try #require(try await store.workflowState().archive)
        #expect(await engine.requests.isEmpty)
        #expect(allocations == (strategy == .automatic ? 2 : 0))
        #expect(allocated.runs.allSatisfy { $0.graph == c.services.freezeModels(in: graph) })
        if strategy == .automatic {
            #expect(allocated.runs.compactMap { $0.planCheckpoint?.batchSeeds?.assignments.first?.value } == [String(UInt64.max), "0"])
        }
        await c.load() // disk reload must not allocate again
        await c.runBatchStage(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(await engine.requests.count == 2)
        #expect(allocations == (strategy == .automatic ? 2 : 0))
        let parentIndex = strategy == .automatic ? 1 : 0
        let parent = c.runs[parentIndex], record = try #require(parent.planCheckpoint?.records.first { $0.step.node.id == gate.id })
        await c.decideHuman(stepID: record.id, value: .text("accepted"), expectedTask: try #require(record.step.humanTask))
        let frozenParent = c.runs[parentIndex]
        let next = try await c.createNextBatchStage(parentRunIDs: [parent.id], repetitions: 2,
            seedStrategy: strategy == .automatic ? .fixed : .automatic)
        let scheduled = Array(c.runs.suffix(2))
        await c.runBatchStage(next)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.runs[parentIndex] == frozenParent)
        #expect(await engine.requests.count == 4)
        #expect(c.runs.suffix(2).allSatisfy { $0.steps.first(where: { $0.node.id == generate.id })?.node.parameters["seed"] == .text(strategy == .automatic ? "0" : String(UInt64.max)) })
        for (child, queued) in zip(c.runs.suffix(2), scheduled) {
            let expected = queued.planCheckpoint?.batchSeeds?.assignments.first { $0.path == [.node(later.id)] }?.value ?? String(UInt64.max)
            #expect(child.steps.first { $0.node.id == later.id }?.node.parameters["seed"] == .text(expected))
        }
        try await c.close(); let saved = try #require(try await store.workflowState().archive); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive == saved)
        try await reopened.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func workflowSaveStatusTracksCapturedVersionAndFailureRetry() async throws {
        let (_, store, _, c) = try await fixture()
        c.addBlankGraph(name: "Save state fixture")
        #expect(c.savePresentation == "unsaved")
        try await c.saveExplicitEdits()
        #expect(c.savePresentation == "saved")
        var changed = false
        c.beforeHistorySave = {
            if !changed { changed = true; c.addNode(operationID: "d.value.input") }
        }
        try await c.saveExplicitEdits()
        #expect(c.savePresentation == "unsaved", "Saving the preceding version does not save the edit made while its transaction was pending")
        c.beforeHistorySave = { throw WorkflowIssue("controlled save status failure") }
        await #expect(throws: (any Error).self) { try await c.saveExplicitEdits() }
        #expect(c.savePresentation == "failed")
        c.beforeHistorySave = {}
        await c.save()
        #expect(c.savePresentation == "saved")
        let persisted = try #require(try await store.workflowState().archive)
        #expect(persisted.graphs == c.graphs)
        try await c.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func containerSixAttemptsSelectTwoReachSecondGateWithoutReplaying() async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("fixed full value"))
        let a = try #require(c.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let b = try #require(c.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        var template = try #require(c.registry.operation("d.text.template")).definition.makeNode()
        template.parameters["template"] = .text("Selected title: {{input}}")
        let graph = WorkflowGraph(nodes: [input, a, template, b], connections: [.init(sourceNode: input.id, targetNode: a.id), .init(sourceNode: a.id, targetNode: template.id), .init(sourceNode: template.id, targetNode: b.id)])
        let empty = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: empty.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(b.id), pins: [], repetitions: 6, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.batchStages[0].attempts.map(\.state) == Array(repeating: .waiting, count: 6))
        let scope = WorkflowContainerScope(stageID: stage, path: [.node(a.id)])
        let snapshot = try c.containerSnapshot(scope)
        #expect(snapshot.collectionComplete && snapshot.calls.count == 6)
        let choices = snapshot.calls.enumerated().map { index, call in
            WorkflowContainerChoice(call: .init(address: call.address, stepID: call.id), selectedIDs: [1, 4].contains(index) ? ["value"] : [])
        }
        let result = try await c.submitContainer(snapshot, choices: choices)
        let next = try #require(result.nextStageID)
        #expect(c.runs.count == 8)
        #expect(try await c.submitContainer(snapshot, choices: choices) == result)
        #expect(c.runs.count == 8 && c.containerSubmissions.count == 1)
        let parents = Array(c.runs.prefix(6))
        await c.runBatchStage(next)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(Array(c.runs.prefix(6)) == parents)
        #expect(c.runs.suffix(2).allSatisfy { $0.planCheckpoint?.records.contains(where: { $0.step.node.id == b.id && $0.step.status == .waiting }) == true })
        #expect(parents.allSatisfy { $0.planCheckpoint?.records.contains(where: { $0.step.node.id == template.id }) == false })
        for child in c.runs.suffix(2) {
            let processed = try #require(child.planCheckpoint?.records.first { $0.step.node.id == template.id })
            #expect(processed.step.inputs["input"] == .data(.text("fixed full value")))
            let output = try #require(processed.step.outputs["output"]?.asset)
            #expect(try await c.services.readText(output) == "Selected title: fixed full value")
        }
        #expect(await engine.requests.isEmpty) // Service fixture only, not real model evidence.
        let saved = try #require(try await store.workflowState().archive)
        #expect(saved.containerSubmissions == [result] && saved.version == 4)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let cold = try #require(try await reopened.workflowState().archive)
        #expect(cold.runs.count == 8 && cold.containerSubmissions == [result])
        try await reopened.close()
    }

    @Test func containerSaveFailureRetainsOneIntentAndDoesNotDispatch() async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("full value"))
        let a = try #require(c.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let b = try #require(c.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let graph = WorkflowGraph(nodes: [input, a, b], connections: [.init(sourceNode: input.id, targetNode: a.id), .init(sourceNode: a.id, targetNode: b.id)])
        let empty = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: empty.revision)
        await c.load()
        let stage = try await c.createBatchStage(selection: .through(b.id), pins: [], repetitions: 2, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        let scope = WorkflowContainerScope(stageID: stage, path: [.node(a.id)])
        let snapshot = try c.containerSnapshot(scope)
        let choices = snapshot.calls.map { WorkflowContainerChoice(call: .init(address: $0.address, stepID: $0.id), selectedIDs: ["value"]) }
        c.beforeHistorySave = { throw WorkflowIssue("controlled container save failure") }
        await #expect(throws: (any Error).self) { try await c.submitContainer(snapshot, choices: choices) }
        let pending = try #require(c.containerSubmissions.first)
        let frozen = c.runs
        #expect(c.hasPendingSaves && c.runs.count == 4)
        #expect(c.services.activity.current == nil, "Applied decisions show pending save, not the obsolete waiting call")
        #expect(try await store.workflowState().archive?.runs.count == 2)
        #expect(await engine.requests.isEmpty)
        c.beforeHistorySave = {}
        #expect(try await c.retryContainerSaving(scope) == pending)
        #expect(c.runs == frozen && !c.hasPendingSaves)
        #expect(try await store.workflowState().archive?.containerSubmissions == [pending])
        try await c.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    private func containerFixture(autoCollect: Bool = false) async throws -> (ProjectStore, WorkflowFixtureEngine, WorkflowController, WorkflowNode, WorkflowNode, UUID) {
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

    @Test(arguments: [false, true]) func settledContainerRetiresOnlyItsExactWaitingActivity(accept: Bool) async throws {
        let (store, engine, c, node, _, stage) = try await containerFixture()
        let scope = WorkflowContainerScope(stageID: stage, path: [.node(node.id)])
        let snapshot = try c.containerSnapshot(scope)
        let activity = try #require(c.services.activity.current)
        #expect(activity.finished && activity.phase == "waiting")
        // Another run, even at the same node, cannot retire the current call.
        c.services.activity.reconcileWaiting(in: c.runs.first { $0.id != activity.address?.runID })
        #expect(c.services.activity.current == activity)
        let call = try #require(snapshot.calls.first { $0.address == activity.address && $0.id == activity.stepID })
        try c.editContainerSelection(call: .init(address: call.address, stepID: call.id), input: try #require(call.step.inputs["input"]), selectedIDs: [])
        #expect(c.services.activity.current == activity, "Selection alone is not adoption")
        let current = try c.containerSnapshot(scope)
        let choices = current.calls.map { WorkflowContainerChoice(call: .init(address: $0.address, stepID: $0.id), selectedIDs: accept ? ["value"] : []) }
        _ = try await c.submitContainer(current, choices: choices, endAll: !accept)
        #expect(c.services.activity.current == nil)
        #expect(await engine.requests.isEmpty)
        #expect(c.runs.first { $0.id == call.address.runID }?.status == (accept ? .waiting : .rejected))
        let settledRun = try #require(c.runs.first { $0.id == call.address.runID })
        let leaf = c.services.activity
        for (address, stepID) in [(call.address.appending(.iteration(1)), call.id), (call.address, UUID())] {
            leaf.begin(.init(node: node, stepID: stepID, inputs: [:], address: address, graphID: activity.graphID))
            leaf.end(phase: "waiting")
            let other = leaf.current
            leaf.reconcileWaiting(in: settledRun)
            #expect(leaf.current == other, "Same node in another nested call or step remains distinct")
        }
        leaf.begin(.init(node: node, stepID: call.id, inputs: [:], address: call.address, graphID: activity.graphID))
        leaf.update(phase: "releasing")
        leaf.reconcileWaiting(in: settledRun)
        #expect(leaf.current?.phase == "releasing" && leaf.current?.finished == false)
        try await c.close(); try await store.close()
    }

    @Test(arguments: [false, true]) func containerCommitRejectsConcurrentDraftAndCancellation(cancel: Bool) async throws {
        let (store, engine, c, a, _, _) = try await containerFixture()
        let first = try #require(c.runs.first)
        let second = try #require(c.runs.last?.planCheckpoint?.records.first { $0.step.node.id == a.id })
        // Single-call scope deliberately leaves another run available for draft editing.
        let snapshot = try c.containerSnapshot(.init(runID: first.id, path: [.node(a.id)]))
        let record = try #require(snapshot.calls.first)
        let choices = [WorkflowContainerChoice(call: .init(address: record.address, stepID: record.id), selectedIDs: ["value"])]
        let gate = WorkflowSubmitGate()
        c.beforeContainerDecisionCommit = { await gate.wait() }
        let work = Task { try await c.submitContainer(snapshot, choices: choices) }
        for _ in 0..<2000 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(1)) }
        try #require(await gate.entered)
        if cancel { await c.cancel() }
        else { try c.editContainerSelection(call: .init(address: second.address, stepID: second.id), input: try #require(second.step.inputs["input"]), selectedIDs: ["value"]) }
        await gate.open()
        await #expect(throws: (any Error).self) { try await work.value }
        #expect(c.containerSubmissions.isEmpty && c.runs.count == 2)
        #expect(c.runs[0].planCheckpoint?.records.first { $0.id == record.id }?.step.decision == nil)
        if !cancel { #expect(c.runs[1].planCheckpoint?.records.first { $0.id == second.id }?.step.containerSelectionDraft == ["value"]) }
        #expect(await engine.requests.isEmpty)
        c.beforeContainerDecisionCommit = {}; try await c.close(); try await store.close()
    }

    @Test func collectionFrozenInputSurvivesDecisionUndoAndColdReopen() async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture()
        let baseline = try #require(c.assetCollection)
        #expect(baseline.legacyRuntimeKeys.isEmpty)
        let snapshot = try c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)]))
        let call = try #require(snapshot.calls.first), full = try #require(call.step.inputs["input"])
        let source = WorkflowLibrarySource.runtime(try .init(call: .init(address: call.address, stepID: call.id), port: "input", value: full, itemID: "value", input: true))
        #expect(!baseline.contains(source))
        var legacy = WorkflowAssetCollection(legacyAssetIDs: [], legacyRuntimeKeys: [source.key])
        #expect(legacy.contains(source))
        let changed = WorkflowLibrarySource.runtime(try .init(call: .init(address: call.address, stepID: call.id), port: "input", value: .data(.text("changed content version")), itemID: "value", input: true))
        #expect(changed.key != source.key && !legacy.contains(changed))
        legacy.excluded.insert(source.key)
        #expect(!legacy.contains(source))
        try await c.setCollected([source], collected: true, owner: try #require(c.assetLibraryOwner))
        let collected = c.assetCollection
        #expect(collected?.contains(source) == true && collected?.contains(changed) == false)
        try await c.setCollected([source], collected: true, owner: try #require(c.assetLibraryOwner))
        #expect(c.assetCollection == collected && c.assetCollection?.included.count == 1)
        try await c.undoCollection(); #expect(c.assetCollection == baseline)
        try await c.redoCollection(); #expect(c.assetCollection == collected)
        let choices = snapshot.calls.enumerated().map { index, call in WorkflowContainerChoice(call: .init(address: call.address, stepID: call.id), selectedIDs: index == 0 ? ["value"] : []) }
        let decision = try await c.submitContainer(snapshot, choices: choices)
        #expect(decision.nextStageID != nil)
        if case .runtime(let ref) = source { #expect(try ref.resolve(in: c.runs) == full) }
        #expect(c.assetCollection == collected)
        // An old CAS cannot overwrite a later collection change.
        await #expect(throws: (any Error).self) { try await store.setAssetCollection([source], collected: false, expected: baseline) }
        let frozen = c.runs
        try await c.close(); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        let saved = try #require(try await cold.workflowState().archive)
        #expect(saved.assetCollection == collected && saved.runs == frozen)
        #expect(try await cold.initializeAssetCollection() == collected)
        #expect(await engine.requests.isEmpty)
        try await cold.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func containerCollectionFailureRetriesOrganizationOnly() async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture(autoCollect: true)
        #expect(c.collectionRequests.isEmpty)
        let snapshot = try c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)]))
        let choices = snapshot.calls.enumerated().map { index, call in WorkflowContainerChoice(call: .init(address: call.address, stepID: call.id), selectedIDs: index == 0 ? ["value"] : []) }
        let submission = try await c.submitContainer(snapshot, choices: choices)
        #expect(c.collectionRequests.count == 1)
        let request = try #require(c.collectionRequests.first)
        let frozen = c.runs
        await c.processCollectionRequests { _ in throw WorkflowIssue("controlled folder save failure") }
        #expect(c.collectionRequests[0].error != nil && !c.collectionRequests[0].completed)
        #expect(c.assetCollection?.included.count == 1 && c.runs == frozen)
        let pending = try #require(try await store.workflowState().archive)
        #expect(pending.collectionRequests == c.collectionRequests)
        await c.load()
        var writes = 0
        await c.processCollectionRequests(retryFailed: true) { value in
            #expect(value.id == request.id && value.sources == request.sources); writes += 1
        }
        #expect(writes == 1 && c.collectionRequests[0].completed && c.runs == frozen)
        await c.processCollectionRequests(retryFailed: true) { _ in writes += 1 }
        #expect(writes == 1)
        let continued = try await c.continueContainerSubmission(submission)
        #expect(continued == submission.nextStageID && c.runs.count == 3)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive?.collectionRequests?.first?.completed == true)
        try await reopened.close()
    }

    @Test func singleContainerContinuationFreezesParentAgainstOldResume() async throws {
        let (store, engine, c, a, b, _) = try await containerFixture()
        await c.run(target: b.id, only: false)
        let run = try #require(c.runs.last)
        let snapshot = try c.containerSnapshot(.init(runID: run.id, path: [.node(a.id)]))
        let record = try #require(snapshot.calls.first)
        let result = try await c.submitContainer(snapshot, choices: [.init(call: .init(address: record.address, stepID: record.id), selectedIDs: ["value"])])
        #expect(result.nextStageID != nil)
        let frozen = c.runs
        await c.resume(runID: run.id); await c.stopPausedRun(runID: run.id)
        #expect(c.runs == frozen && !c.hasPendingSaves)
        let id = try #require(result.nextStageID)
        await c.runBatchStage(id)
        #expect(c.runs.first { $0.id == run.id } == frozen.first { $0.id == run.id })
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func manualCollectionSameIDCommitsOnce() async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture()
        let record = try #require(c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)])).calls.first)
        let source = WorkflowLibrarySource.runtime(try .capture(record, port: "preview"))
        let owner = try #require(c.assetLibraryOwner), requestID = UUID()
        let firstGate = WorkflowSubmitGate(), secondGate = WorkflowSubmitGate()
        var entered = 0
        c.beforeCollectionRequestCommit = {
            entered += 1
            if entered == 1 { await firstGate.wait() } else { await secondGate.wait() }
        }
        let first = Task { try await c.requestCollection([source], owner: owner, folderID: nil, requestID: requestID) }
        try await waitForRepairGate(firstGate)
        let second = Task { try await c.requestCollection([source], owner: owner, folderID: nil, requestID: requestID) }
        try await waitForRepairGate(secondGate)
        await firstGate.open(); await secondGate.open()
        let firstID = try await first.value, secondID = try await second.value
        #expect(firstID == secondID && c.collectionRequests.count == 1 && !c.hasPendingSaves)
        #expect(try await store.workflowState().archive?.collectionRequests == c.collectionRequests)
        await #expect(throws: (any Error).self) { try await c.requestCollection([source], owner: owner, folderID: UUID(), requestID: requestID) }
        let frozen = c.runs
        var classifications = 0
        await c.processCollectionRequests { _ in classifications += 1 }
        await c.processCollectionRequests { _ in classifications += 1 }
        #expect(classifications == 1 && c.runs == frozen)
        #expect(await engine.requests.isEmpty)
        c.beforeCollectionRequestCommit = {}; try await c.close(); try await store.close()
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

    @Test func containerOriginalDropCapturesWithoutWritingThenInsertsOneUndoGroup() async throws {
        let (root, store, engine, c) = try await fixture()
        let file = root.appendingPathComponent("drop.png"); try workflowFixturePNG(width: 512, height: 512).write(to: file)
        let document = try #require(await store.snapshot().documents.first?.id)
        let manifest = try await store.importImageReference(at: file, name: "drop", documentID: document)
        let asset = try #require(manifest.assets.first)
        await c.load()
        let before = try await store.workflowState().archive
        let token = try await store.readOnlyAsset(id: asset.id).token
        let afterRead = try await store.workflowState().archive
        #expect(token.registeredReference == nil && afterRead == before)
        let owner = try #require(c.assetLibraryOwner), target = try #require(c.canvasInsertionTarget())
        let sources = try await c.resolveLibraryDrop([.original(token)], owner: owner, target: target)
        try await c.insertLibrarySources(sources, owner: owner, target: target, x: 200, y: 100)
        #expect(c.graphs.count == 1 && c.graph?.nodes.count == 1 && c.graph?.nodes.first?.assetReference != nil)
        c.undo(); #expect(c.graphs.isEmpty)
        #expect(try Data(contentsOf: file) == workflowFixturePNG(width: 512, height: 512))
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func containerMixedFailurePreservesUnavailableCandidateForNativeReview() async throws {
        let (_, store, engine, c) = try await fixture()
        await engine.failSecond()
        c.addExample("containerImages")
        let generate = try #require(c.graph?.nodes.first { $0.operationID == "d.image.generate" })
        c.setParameter(nodeID: generate.id, key: "count", value: .integer(3))
        let graph = try #require(c.graph)
        let gate = try #require(graph.nodes.first { $0.operationID == WorkflowAssetContainer.filterID })
        let stage = try await c.createBatchStage(selection: .through(try #require(graph.nodes.last).id), pins: [], repetitions: 1,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let snapshot = try c.containerSnapshot(.init(stageID: stage, path: [.node(gate.id)]))
        let call = try #require(snapshot.calls.first), value = try #require(call.step.inputs["input"])
        let items = try WorkflowAssetContainer.items(in: value)
        #expect(items.count == 3 && items.filter(\.selectable).count == 2)
        let unavailable = try #require(items.first { !$0.selectable })
        #expect(unavailable.failure != nil)
        let frozen = c.runs
        await #expect(throws: (any Error).self) {
            try await c.submitContainer(snapshot, choices: [.init(call: .init(address: call.address, stepID: call.id), selectedIDs: [unavailable.id])])
        }
        #expect(c.runs == frozen && c.containerSubmissions.isEmpty)
        #expect(await engine.requests.count == 3)
        try await c.close(); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive?.runs == frozen)
        try await cold.close()
        if let path = ProcessInfo.processInfo.environment["D_MIXED_CONTAINER_NATIVE_FIXTURE"] {
            try FileManager.default.copyItem(at: store.rootURL, to: URL(fileURLWithPath: path))
        }
    }

    @Test func containerImageSubsetUsesVisibleMapAndRetainsOriginalCandidates() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("containerImages")
        let graph = try #require(c.graph)
        let gate = try #require(graph.nodes.first { $0.operationID == WorkflowAssetContainer.filterID })
        let target = try #require(graph.nodes.last)
        let stage = try await c.createBatchStage(selection: .through(target.id), pins: [], repetitions: 1, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(stage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let snapshot = try c.containerSnapshot(.init(stageID: stage, path: [.node(gate.id)]))
        let record = try #require(snapshot.calls.first)
        let candidates = try #require(record.step.inputs["input"]?.candidates)
        #expect(candidates.count == 6)
        let selected = [candidates[1].id.uuidString, candidates[4].id.uuidString]
        let submission = try await c.submitContainer(snapshot, choices: [.init(call: .init(address: record.address, stepID: record.id), selectedIDs: selected)])
        let original = c.runs[0], requests = await engine.requests.count
        await c.runBatchStage(try #require(submission.nextStageID))
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let child = try #require(c.runs.last)
        #expect(child.status == .completed && c.runs[0] == original)
        #expect(child.planCheckpoint?.records.filter { $0.step.node.operationID == "d.image.resize" }.count == 2)
        #expect(child.planCheckpoint?.records.first { $0.step.node.id == gate.id }?.step.decision?.typedOutput == .collection([candidates[1], candidates[4]]))
        #expect(await engine.requests.count == requests)
        try await c.close(); try await store.close()
    }
}


extension WorkflowLifecycleTests {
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


extension WorkflowLifecycleTests {
    @Test func containerSecondGateCommitAndContinuationRemainUniqueAfterColdOpen() async throws {
        let (store, engine, c, a, b, firstStage) = try await containerFixture()
        let first = try c.containerSnapshot(.init(stageID: firstStage, path: [.node(a.id)]))
        let firstChoices = first.calls.map { WorkflowContainerChoice(call: .init(address: $0.address, stepID: $0.id), selectedIDs: ["value"]) }
        let accepted = try await c.submitContainer(first, choices: firstChoices)
        let secondStage = try #require(accepted.nextStageID)
        await c.runBatchStage(secondStage)
        let second = try c.containerSnapshot(.init(stageID: secondStage, path: [.node(b.id)]))
        #expect(second.calls.count == 2 && second.collectionComplete)
        let before = Array(c.runs.prefix(2))
        let choices = second.calls.map { WorkflowContainerChoice(call: .init(address: $0.address, stepID: $0.id), selectedIDs: ["value"]) }
        let decided = try await c.submitContainer(second, choices: choices)
        let finalStage = try #require(decided.nextStageID)
        #expect(c.runs.count == 6)
        #expect(try await c.submitContainer(second, choices: choices) == decided)
        #expect(try await c.continueContainerSubmission(decided) == finalStage)
        await c.runBatchStage(finalStage)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.runs.suffix(2).allSatisfy { $0.status == .completed })
        #expect(Array(c.runs.prefix(2)) == before && c.containerSubmissions.count == 2)
        #expect(await engine.requests.isEmpty)
        let frozenRuns = c.runs, submissions = c.containerSubmissions
        try await c.close()
        let saved = try await store.workflowState().archive
        #expect(saved?.runs == frozenRuns && saved?.containerSubmissions == submissions)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive == saved)
        try await reopened.close()
    }
}

extension WorkflowLifecycleTests {
    @Test(arguments: [false, true]) func containerExternalFileDropKeepsImportWhenTargetChanges(changed: Bool) async throws {
        let (root, store, engine, c) = try await fixture()
        let file = root.appendingPathComponent("canvas-drop.png")
        let bytes = try workflowFixturePNG(width: 512, height: 512); try bytes.write(to: file)
        let owner = try #require(c.assetLibraryOwner), target = try #require(c.canvasInsertionTarget())
        if changed { c.onChange = { c.onChange = {}; c.addBlankGraph(name: "new destination") } }
        let inserted = try await c.importCanvasFile(file, owner: owner, target: target, x: 200, y: 120)
        #expect(inserted == !changed)
        #expect(c.availableAssets.count == 1)
        #expect(try Data(contentsOf: file) == bytes)
        if changed { #expect(c.graph?.name == "new destination" && c.graph?.nodes.isEmpty == true) }
        else {
            #expect(c.graph?.nodes.count == 1 && c.graph?.nodes.first?.assetReference?.assetID == c.availableAssets.first?.id)
            c.undo(); #expect(c.graphs.isEmpty)
            #expect(await store.snapshot().assets.count == 1)
        }
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
    @Test func containerExternalInvalidFileLeavesNoPlaceholder() async throws {
        let (root, store, engine, c) = try await fixture()
        let file = root.appendingPathComponent("invalid.png"); try Data("not an image".utf8).write(to: file)
        let owner = try #require(c.assetLibraryOwner), target = try #require(c.canvasInsertionTarget())
        await #expect(throws: (any Error).self) { try await c.importCanvasFile(file, owner: owner, target: target, x: 0, y: 0) }
        #expect(c.graphs.isEmpty && c.availableAssets.isEmpty)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
    @Test func containerAndLegacyHumanRequireSeparateExplicitContinuation() async throws {
        let (_, store, engine, c) = try await fixture()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("original"))
        let a = try #require(c.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let human = try #require(c.registry.operation("d.control.human")).definition.makeNode()
        let b = try #require(c.registry.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let graph = WorkflowGraph(nodes: [input, a, human, b], connections: [
            .init(sourceNode: input.id, targetNode: a.id), .init(sourceNode: a.id, targetNode: human.id), .init(sourceNode: human.id, targetNode: b.id)])
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision)
        await c.load()
        let first = try await c.createBatchStage(selection: .through(b.id), pins: [], repetitions: 1, expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(first)
        let snapshot = try c.containerSnapshot(.init(stageID: first, path: [.node(a.id)]))
        let record = try #require(snapshot.calls.first)
        let decided = try await c.submitContainer(snapshot, choices: [.init(call: .init(address: record.address, stepID: record.id), selectedIDs: ["value"])])
        #expect(c.runs.allSatisfy { $0.planCheckpoint?.records.contains { $0.step.node.id == human.id } == false })
        let parent = c.runs[0]
        await c.runBatchStage(try #require(decided.nextStageID))
        let child = try #require(c.runs.last)
        let waiting = try #require(child.planCheckpoint?.records.first { $0.step.node.id == human.id })
        #expect(waiting.step.status == .waiting && waiting.step.inputs["input"] == .data(.text("original")))
        await c.decideHuman(stepID: waiting.id, value: .text("approved"), expectedTask: try #require(waiting.step.humanTask))
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.runs.allSatisfy { $0.planCheckpoint?.records.contains { $0.step.node.id == b.id } == false })
        let humanParent = try #require(c.runs.last)
        let next = try await c.createNextBatchStage(parentRunIDs: [humanParent.id], repetitions: 1)
        await c.runBatchStage(next)
        #expect(c.runs[0] == parent && c.runs[1] == humanParent)
        let last = try #require(c.runs.last?.planCheckpoint?.records.first { $0.step.node.id == b.id })
        #expect(last.step.status == .waiting && last.step.inputs["input"] == .data(.text("approved")))
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
}


extension WorkflowLifecycleTests {
    @Test func collectionDrainIncludesRequestsArrivingDuringClassification() async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture()
        let calls = try c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)])).calls
        let owner = try #require(c.assetLibraryOwner)
        let first = WorkflowLibrarySource.runtime(try .capture(try #require(calls.first), port: "preview"))
        let second = WorkflowLibrarySource.runtime(try .capture(try #require(calls.last), port: "preview"))
        let firstID = try await c.requestCollection([first], owner: owner, folderID: nil, requestID: UUID())
        let gate = WorkflowSubmitGate()
        var classified: [String] = []
        let drain = Task {
            await c.processCollectionRequests { request in
                classified.append(request.id)
                if request.id == firstID { await gate.wait() }
            }
        }
        try await waitForRepairGate(gate)
        let secondID = try await c.requestCollection([second], owner: owner, folderID: nil, requestID: UUID())
        await c.processCollectionRequests { _ in Issue.record("A competing drain acquired ownership") }
        await gate.open(); await drain.value
        #expect(classified == [firstID, secondID])
        #expect(c.collectionRequests.count == 2 && c.collectionRequests.allSatisfy(\.completed))
        let frozen = c.runs
        await c.processCollectionRequests { _ in Issue.record("Completed collection ran twice") }
        #expect(c.runs == frozen && !c.collectingAssets)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
}


extension WorkflowLifecycleTests {
    @Test func cancellingCloseNotifiesPendingCollectionReadiness() async throws {
        let (store, _, c, a, _, stage) = try await containerFixture()
        let call = try #require(c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)])).calls.first)
        _ = try await c.requestCollection([.runtime(try .capture(call, port: "preview"))], owner: try #require(c.assetLibraryOwner), folderID: nil, requestID: UUID())
        try await c.prepareForClose()
        #expect(!c.collectionDrainReady)
        let changed = Mutex(false)
        withObservationTracking { _ = c.collectionDrainReady } onChange: { changed.withLock { $0 = true } }
        c.cancelClosing()
        #expect(changed.withLock { $0 } && c.collectionDrainReady)
        await c.processCollectionRequests { _ in }
        let completed = c.collectionRequests.allSatisfy { $0.completed }
        #expect(completed)
        try await c.close(); try await store.close()
    }
}


extension WorkflowLifecycleTests {
    @Test func containerDisplayEpochsSeparateLayoutDraftAndCollectionFromContent() async throws {
        let (store, engine, c, a, b, stage) = try await containerFixture()
        let beforeA = c.containerDisplayRevision(for: a), beforeB = c.containerDisplayRevision(for: b)
        c.moveNode(id: a.id, x: 144, y: 288)
        #expect(c.containerDisplayRevision(for: a) == beforeA && c.containerDisplayRevision(for: b) == beforeB)
        let snapshot = try c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)]))
        let record = try #require(snapshot.calls.first), input = try #require(record.step.inputs["input"])
        try c.editContainerSelection(call: .init(address: record.address, stepID: record.id), input: input, selectedIDs: ["value"])
        #expect(c.containerDisplayRevision(for: a) != beforeA)
        #expect(c.containerDisplayRevision(for: b) == beforeB, "Unrelated container draft does not invalidate history projection")
        let afterDraft = c.containerDisplayRevision(for: a)
        let source = WorkflowLibrarySource.runtime(try .init(call: .init(address: record.address, stepID: record.id), port: "input", value: input, itemID: "value", input: true))
        try await c.setCollected([source], collected: true, owner: try #require(c.assetLibraryOwner))
        #expect(c.containerDisplayRevision(for: a) == afterDraft && c.containerDisplayRevision(for: b) == beforeB)
        let fresh = try c.containerSnapshot(snapshot.scope)
        _ = try await c.submitContainer(fresh, choices: fresh.calls.map { .init(call: .init(address: $0.address, stepID: $0.id), selectedIDs: ["value"]) })
        #expect(c.containerDisplayRevision(for: b) != beforeB, "Real decision/next-stage content invalidates dependent cards")
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func codedOperationFailureSurvivesSaveAndColdReadWithoutTranslatingDiagnosis() async throws {
        let (_, store, engine, _) = try await fixture()
        let definition = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition
        let registry = try WorkflowRegistry(operations: [.init(definition: definition, execute: { _, _ in
            throw WorkflowIssue("original fixture failure", code: "container.issue.inputType")
        })])
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: session, registry: registry, resolveModel: { _, _ in throw WorkflowIssue("No model in this fixture") })
        let controller = WorkflowController(services: services, registry: registry)
        await controller.load(); controller.addBlankGraph(); controller.addNode(operationID: "d.value.input")
        let node = try #require(controller.graph?.nodes.last)
        controller.setDataConfiguration(nodeID: node.id, value: .init(value: .text("frozen original")))
        await controller.run(target: node.id, only: false)
        let run = try #require(controller.runs.last), step = try #require(run.steps.last)
        #expect(run.status == .failed && step.error == "original fixture failure" && step.errorCode == "container.issue.inputType")
        #expect(controller.errorCode == "container.issue.inputType")
        try await controller.close(); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive?.runs.last == run)
        #expect(await engine.requests.isEmpty)
        try await cold.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func b4PinnedScopeComparesOnlyRelevantExecutionSemantics() async throws {
        let (_, store, engine, c) = try await fixture()
        var a = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        a.dataConfiguration = .init(value: .text("old"))
        let b = try #require(c.registry.operation("d.value.return")).definition.makeNode()
        let z = try #require(c.registry.operation("d.value.return")).definition.makeNode()
        let graph = WorkflowGraph(nodes: [a,b,z], connections: [.init(sourceNode: a.id, targetNode: b.id), .init(sourceNode: b.id, targetNode: z.id)])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load(); await c.run(target: a.id, only: false)
        let source = try #require(c.runs.last?.planCheckpoint?.records.first)
        let pin = WorkflowHistoricalInput(destinationNodeID: b.id, destinationPort: "input", sourceCall: .init(address: source.address, stepID: source.id), sourcePort: "output")
        await c.runScoped(.downstream(a.id, includingAnchor: false), pins: [pin], expectedGraphID: graph.id, expectedRevision: graph.revision)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        c.setDataConfiguration(nodeID: a.id, value: .init(value: .text("new outside scope")))
        #expect(c.presentationStatus(for: b.id)?.comparison == .matching)
        #expect(c.presentationStatus(for: z.id)?.comparison == .matching)
        c.setDataConfiguration(nodeID: z.id, value: .init(value: .text("changed downstream")))
        #expect(c.presentationStatus(for: b.id)?.comparison == .matching)
        #expect(c.presentationStatus(for: z.id)?.comparison == .changed)
        c.undo()
        c.setDataConfiguration(nodeID: b.id, value: .init(value: .text("changed own input")))
        #expect(c.presentationStatus(for: b.id)?.comparison == .changed)
        #expect(await engine.requests.isEmpty)
        try await c.close(); try await store.close()
    }

    @Test func b4PauseIntentSurvivesProgressAndStopsNextDispatch() async throws {
        let gate = WorkflowSubmitGate()
        let (_, store, engine, c) = try await fixture()
        await engine.suspend(using: gate)
        c.addExample("text"); let graph = try #require(c.graph)
        let stage = try await c.createBatchStage(selection: .through(graph.nodes[1].id), pins: [], repetitions: 2, expectedGraphID: graph.id, expectedRevision: graph.revision)
        let work = Task { await c.runBatchStage(stage) }
        for _ in 0..<2000 { if await !engine.requests.isEmpty { break }; try await Task.sleep(for: .milliseconds(1)) }
        try #require(await engine.requests.count == 1)
        c.pause(); c.services.progressEvent(.init("savingResult"))
        #expect(c.pausePendingPresentation == "batchPausePending")
        #expect(!c.canPausePresentation && c.batchStages[0].state == .running)
        await gate.open(); await work.value
        #expect(c.pausePendingPresentation == nil && c.batchStages[0].state == .paused)
        #expect(c.batchStages[0].attempts[1].state == .queued)
        #expect(await engine.requests.count == 1)
        try await c.close(); try await store.close()
    }
}

extension WorkflowLifecycleTests {
    @Test func b4ComparisonDistinguishesKnownMissingAndFailedWithoutReanalysisOnLayout() async throws {
        let (_, store, _, c) = try await fixture(); c.addExample("template")
        let g = try #require(c.graph)
        await c.run(target: g.nodes[3].id, only: false)
        c.setParameter(nodeID: g.nodes[0].id, key: "text", value: .text("different"))
        #expect(c.presentationStatus(for: g.nodes[0].id)?.comparison == .changed)
        #expect(c.presentationStatus(for: g.nodes[2].id)?.comparison == .missingUpstream)
        c.undo()
        var bad = g.nodes[0]; bad.dataConfiguration = .init(value: .number(.infinity, unit: nil))
        c.updateNode(bad, in: g.id)
        guard case .unavailable = c.presentationStatus(for: bad.id)?.comparison else { Issue.record("Encoding failure must remain comparison failure, not user change"); return }
        c.undo(); #expect(c.presentationStatus(for: bad.id)?.comparison == .matching)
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
    func ordinaryProjectRandomCapturesOneSeedAndPreservesItThroughRetryAndColdRead(only: Bool) async throws {
        let (_, store, engine, c) = try await fixture()
        var node = try #require(c.registry.operation("d.image.generate")).definition.makeNode()
        node.parameters["promptText"] = .text("CPU seed ownership fixture")
        node.parameters["count"] = .integer(1)
        node.parameters["randomSeed"] = .flag(true)
        node.parameters["seed"] = .text("unfinished")
        let graph = WorkflowGraph(nodes: [node])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load()
        var allocations = 0
        c.batchSeedSource = { allocations += 1; return 42 }
        await engine.configure(failure: .backendFailed("Controlled failure after capture"))
        await c.run(target: node.id, only: only)
        let failed = try #require(c.runs.last)
        #expect(allocations == 1)
        #expect(failed.planCheckpoint?.batchSeeds?.singleRun == true)
        #expect(failed.steps.first?.node.parameters["seed"] == .text("42"))
        let failedStep = try #require(failed.steps.first)
        try #require(failedStep.outputs["output"]?.candidates.first?.asset == nil)
        await engine.configure()
        await c.retryFailedCandidates(stepID: failedStep.id)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        #expect(c.runs.last?.status == .completed && allocations == 1)
        let requests = await engine.requests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { if case .image(let value) = $0.input { value.seed == 42 } else { false } })
        #expect(c.graph?.nodes.first?.parameters["seed"] == .text("unfinished"))
        try await c.close(); let saved = try #require(try await store.workflowState().archive); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive == saved)
        try await cold.close()
    }

    @Test func ordinaryRandomFailedCandidateRetryKeepsSuccessfulFilesAndFrozenSeed() async throws {
        let (_, store, engine, c) = try await fixture()
        var node = try #require(c.registry.operation("d.image.generate")).definition.makeNode()
        node.parameters["promptText"] = .text("CPU partial candidate fixture")
        node.parameters["count"] = .integer(2)
        node.parameters["randomSeed"] = .flag(true)
        node.parameters["seed"] = .text("unfinished")
        let graph = WorkflowGraph(nodes: [node])
        let initial = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: initial.revision)
        await c.load(); await engine.failSecond()
        var allocations = 0
        c.batchSeedSource = { allocations += 1; return 42 }
        await c.run(target: node.id, only: false)
        let source = try #require(c.runs.last), step = try #require(source.steps.last)
        let candidates = try #require(step.outputs["output"]?.candidates)
        try #require(candidates.count == 2 && candidates[0].asset != nil && candidates[1].asset == nil)
        await c.retryFailedCandidates(stepID: step.id)
        try #require(c.errorMessage == nil, Comment(rawValue: c.errorMessage ?? ""))
        let retried = try #require(c.runs.last)
        #expect(retried.id != source.id && c.runs.first == source)
        let result = try #require(retried.steps.last?.outputs["output"]?.candidates)
        #expect(result.allSatisfy { $0.asset != nil } && result[0] == candidates[0])
        #expect(allocations == 1 && retried.planCheckpoint?.batchSeeds?.singleRun == true)
        let requests = await engine.requests
        #expect(requests.count == 3)
        let seeds: [UInt64] = requests.compactMap { if case .image(let value) = $0.input { value.seed } else { nil } }
        #expect(seeds == [42, 43, 43])
        try await c.close(); let saved = try #require(try await store.workflowState().archive); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive == saved)
        try await cold.close()
    }
}

extension WorkflowLifecycleTests {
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
        let seeds = requests.compactMap { if case .image(let image) = $0.input { image.seed } else { nil } }
        #expect(seeds == (random ? [11, 22] : [11]))
        #expect((original.steps.last?.outputs == next.steps.last?.outputs) == !random)
        try await c.close(); try await store.close()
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
    /// A separate testing-helper per invocation. Only a UUID beneath the private QA
    /// root may be opened. The parent can interrupt *its own* child after the marker.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_R2_CHILD"] != nil))
    func isolatedStoreLifetime() async throws {
        let env = ProcessInfo.processInfo.environment
        let privateRoot = try #require(env["D_TEST_TEMP_DIR"])
        let token = try #require(UUID(uuidString: env["D_R2_CHILD"] ?? ""))
        let base = URL(fileURLWithPath: privateRoot).appendingPathComponent("QA-" + token.uuidString)
        let project = base.appendingPathComponent("Test.dproject")
        let action = try #require(env["D_R2_ACTION"])
        let clock = ContinuousClock()
        let start = clock.now
        if action == "temporary" {
            let cache = try await ChatTemporaryStorage.create(in: base)
            let chat = ChatSession(title: "Temporary")
            var state = ChatState()
            state.sessions = [chat]
            state.selectedSessionID = chat.id
            try await cache.store.saveChatState(state, expectedRevision: 0)
            try Data("\(getpid()) \(action)".utf8).write(to: base.appendingPathComponent("checkpoint"), options: .withoutOverwriting)
            try await Task.sleep(for: .seconds(10))
            try await cache.store.close()
            throw WorkflowIssue("Child was not interrupted")
        }
        if action == "recoverTemp" { try await ChatTemporaryStorage.recoverAbandoned(in: base) }
        let store: ProjectStore
        if action == "initialize" {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            store = try await ProjectStore.create(at: project, name: token.uuidString)
        } else {
            store = try await ProjectStore.open(at: project)
            try #require(await store.snapshot().name == token.uuidString)
        }
        let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: "fixture.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
            imageCapability: .scalableKlein4B)
        let c = WorkflowController(services: WorkflowServices(store: store, session: session,
            defaultIdentity: { _ in "unavailable" }, resolveText: { throw WorkflowIssue("unexpected") },
            resolveImage: { throw WorkflowIssue("unexpected") }))
        await c.load()
        let loaded = clock.now
        let prior = c.runs.count
        switch action {
        case "initialize":
            c.addBlankGraph()
            c.addNode(operationID: "d.value.input")
            let id = try #require(c.graph?.nodes.first?.id)
            c.setDataConfiguration(nodeID: id, value: .init(value: .text("fixed")))
        case "run":
            let id = try #require(c.graph?.nodes.first { $0.operationID == "d.value.input" }?.id)
            await c.run(target: id, only: false)
            try #require(c.errorMessage == nil && c.runs.count == prior + 1 && c.runs.last?.status == .completed)
        case "imagePublished", "dataPublished", "verifyImage", "verifyData":
            let image = action == "imagePublished" || action == "verifyImage"
            let verify = action.hasPrefix("verify")
            let a = base.appendingPathComponent("A")
            let b = base.appendingPathComponent("B")
            let sources: [WorkflowAssetReference]
            if image, verify {
                sources = try await store.workflowState().archive?.assets.map(\.reference) ?? []
                try #require(sources.count == 1)
            } else if image {
                sources = [try await store.importWorkflowPNG(workflowFixturePNG(), name: "input").record.reference]
            } else { sources = [] }
            func export(_ url: URL) async throws -> WorkflowExportReceipt {
                if image {
                    return try await store.exportWorkflowAssets(sources, name: "image", exportID: token,
                        directory: url, verifyOnly: verify)
                }
                return try await store.exportWorkflowDatum(.text("data"), format: "json", name: "data",
                    exportID: token, directory: url, verifyOnly: verify)
            }
            if verify {
                try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
                await #expect(throws: WorkflowIssue.self) { _ = try await export(b) }
                try #require(try FileManager.default.contentsOfDirectory(atPath: b.path).isEmpty)
                let receipt = try await export(a)
                try #require(receipt.id == token && !receipt.names.isEmpty)
            } else {
                try FileManager.default.createDirectory(at: a, withIntermediateDirectories: false)
                _ = try await export(a)
                try Data("\(getpid()) \(action)".utf8).write(to: base.appendingPathComponent("checkpoint"), options: .withoutOverwriting)
                try await Task.sleep(for: .seconds(10))
                throw WorkflowIssue("Child was not interrupted")
            }
        case "archive":
            let at = base.appendingPathComponent("saved.dbackup")
            let directory = project.appendingPathComponent("Workflows")
            var remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path).count - 3
            try #require(remaining >= 198)
            var batch = 0
            while remaining > 0 {
                let url = batch == 0 ? at : base.appendingPathComponent("saved-\(batch).dbackup")
                let ticket = try #require(try await store.archiveEarlierSnapshots(at: url))
                try #require(ticket.count == min(remaining, 256))
                let removed = try await store.retireArchivedSnapshots(ticket)
                try #require(removed == ticket.count)
                remaining -= removed
                batch += 1
            }
            try #require(try await store.archiveEarlierSnapshots(at: base.appendingPathComponent("none.dbackup")) == nil)
            let copy = base.appendingPathComponent("Recovered.dproject")
            _ = try await ProjectStore.restoreBackup(at: at, to: copy)
            let restored = try await ProjectStore.open(at: copy)
            var old = try #require(try await restored.workflowState().archive)
            try #require(old.runs.count == prior)
            old.graphs[0].name = "Restored"
            _ = try await restored.saveWorkflow(graphs: old.graphs, runs: old.runs, expectedRevision: old.revision)
            try await restored.close()
            let saved = try await ProjectStore.open(at: copy)
            try #require(try await saved.workflowState().archive?.graphs.first?.name == "Restored")
            try await saved.close()
        case "read", "recoverTemp":
            try #require(c.graph?.nodes.count == 1 && c.errorMessage == nil)
        case "assetDurable", "snapshotDurable", "beforeManifest", "manifestPublished":
            let marker = base.appendingPathComponent("checkpoint")
            _ = try await store.publishWorkflowAsset(data: Data("owned".utf8), mediaType: "text/plain",
                metadata: .init(), name: "Test", parents: [], operationID: "d.text.input",
                stepID: nil, request: nil, details: [:], assetID: UUID(), checkpoint: { point in
                    guard String(describing: point) == action else { return }
                    try Data("\(getpid()) \(action)".utf8).write(to: marker, options: .withoutOverwriting)
                    Thread.sleep(forTimeInterval: 10)
                    throw WorkflowIssue("Child was not interrupted")
                })
            Issue.record("Checkpoint not reached")
        default: throw WorkflowIssue("Unexpected child action")
        }
        let before = clock.now
        try await c.close()
        try await store.close()
        let done = clock.now
        #expect(await engine.requests.isEmpty)
        var io = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &io) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
            }
        }
        try #require(rc == 0)
        print("QA-LIFE", getpid(), prior, io.ri_diskio_byteswritten, start.duration(to: loaded),
              loaded.duration(to: before), before.duration(to: done))
    }

    @Test func crossLaunchRunAndNoEditGrowth() async throws {
        let (base, original, _, first) = try await fixture()
        first.addBlankGraph()
        first.addNode(operationID: "d.value.input")
        let inputID = try #require(first.graph?.nodes.first?.id)
        first.setDataConfiguration(nodeID: inputID, value: .init(value: .text("fixed")))
        let root = original.rootURL
        try await first.close()
        try await original.close()
        _ = base
        let clock = ContinuousClock()
        func stats(_ tag: String) throws {
            let urls = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Workflows"), includingPropertiesForKeys: nil)
            var logical = 0, allocated = 0
            for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
                var info = stat()
                try #require(lstat(file.path, &info) == 0)
                logical += Int(info.st_size); allocated += Int(info.st_blocks) * 512
            }
            var io = rusage_info_v2()
            let result = withUnsafeMutablePointer(to: &io) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
                }
            }
            try #require(result == 0)
            print("D1-PROCESS-BYTES", tag, io.ri_diskio_byteswritten)
            print("D1-STATS",tag,urls.count,logical,allocated)
        }
        try stats("initial")
        for j in 1...120 {
            let start = clock.now
            let store = try await ProjectStore.open(at: root)
            let engine = WorkflowFixtureEngine(directory: store.artifactDirectory)
            let session = WorkbenchSession(engine: engine, backendID: "fixture.image", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text", imageCapability: .scalableKlein4B)
            let services = WorkflowServices(store: store, session: session, defaultIdentity: { _ in "unavailable" },
                resolveText: { throw WorkflowIssue("unexpected") }, resolveImage: { throw WorkflowIssue("unexpected") })
            let c = WorkflowController(services: services)
            await c.load()
            let read = start.duration(to: clock.now)
            if j <= 100 {
                let id = try #require(c.graph?.nodes.first(where: { $0.operationID == "d.value.input" })?.id)
                let k = j
                do {
                    await c.run(target: id, only: false)
                    try #require(c.errorMessage == nil && c.runs.last?.status == .completed)
                    if k == 1 || k % 25 == 0 { try stats("run-\(k)") }
                }
            }
            let before = clock.now
            try await c.close()
            print("D1-TIME",j,read,before.duration(to: clock.now))
            try await store.close()
            #expect(await engine.requests.isEmpty)
            if j == 100 || j == 120 { try stats("close-\(j)") }
        }
    }
}
