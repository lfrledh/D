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
            } catch { #expect((error as? DIssue)?.code == "workflow.language.tools.invalidName") }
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
        c.beforeHistorySave = { throw DIssue("publication failure") }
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
        } catch { #expect((error as? DIssue)?.code == "workflow.language.tools.selectionChanged") }
        c.selectedGraphID = nil
        do {
            _ = try c.toolPublicationContext(expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
            Issue.record("Noneditable workflow was accepted")
        } catch { #expect((error as? DIssue)?.code == "workflow.language.tools.notEditable") }
        c.selectedGraphID = before.id; c.selectedNodeIDs = [output]
        for invalidName in ["", "  ", String(repeating: "x", count: 257), String(repeating: "字", count: 86)] {
            do {
                try await c.publishSelection(name: invalidName, registration: registration, inputs: inputs, outputs: outputs, expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
                Issue.record("Invalid selection name was published")
            } catch { #expect((error as? DIssue)?.code == "workflow.language.tools.invalidName") }
            #expect(c.graph == before && c.tools.isEmpty && c.selectedNodeIDs == [output])
            #expect(try await store.workflowState().archive == archiveBeforeName)
        }
        await #expect(throws: DIssue.self) {
            try await c.publishSelection(name: "Stale", registration: registration, inputs: inputs, outputs: outputs,
                                         expectedSelection: [], expectedGraphID: before.id, expectedRevision: before.revision)
        }
        #expect(c.graph == before && c.tools.isEmpty)
        c.beforeHistorySave = {
            do {
                _ = try c.toolPublicationContext(expectedSelection: [output], expectedGraphID: before.id, expectedRevision: before.revision)
                Issue.record("Concurrent publication was accepted during saving")
            } catch { #expect((error as? DIssue)?.code == "workflow.language.tools.saving") }
            throw DIssue("controlled publication failure")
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
        let other = WorkflowController(services: WorkflowServices(store: reopened, session: session) { _, _ in throw DIssue("no model") })
        await other.load()
        let slice = try WorkflowScopePlanner.select(graph: #require(other.graph), selection: .through(target), tools: other.tools, registry: other.registry)
        let error = await other.previewIssue(in: slice, allowReuse: true)
        #expect(error?.code == "workflow.issue.exportGrantRequired")
        try await other.close(); try await reopened.close()
    }
}
