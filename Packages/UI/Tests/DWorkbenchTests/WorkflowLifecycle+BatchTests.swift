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
            let record = try #require((c.runs.first { $0.id == id }?.planCheckpoint?.records ?? []).first { $0.step.node.id == first.id })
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

    @Test func newBatchDoesNotInheritPreviousCancellation() async throws {
        let release = WorkflowSubmitGate()
        let (_, store, engine, c) = try await fixture(release: { await release.wait() })
        c.addExample("text")
        let graph = try #require(c.graph)
        let target = graph.nodes[1].id
        let work = Task { await c.run(target: target, only: false) }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await release.entered }
        #expect(await release.entered)
        await c.cancel(); await release.open(); await work.value
        #expect(c.runs.last?.status == .cancelled)
        let batch = try await c.createBatchStage(selection: .through(target), pins: [], repetitions: 1,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        #expect(c.batchStages.last?.id == batch && c.runs.last?.status == .queued)
        #expect(await engine.requests.count == 1)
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
        c.beforeHistorySave = { if gate.fails { throw DIssue("stop queue save failed") } }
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
                throw DIssue("controlled first image failure")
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
        c.beforeHistorySave = { throw DIssue("controlled container save failure") }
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
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await gate.entered }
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

    @Test func containerCollectionFailureRetriesOrganizationOnly() async throws {
        let (store, engine, c, a, _, stage) = try await containerFixture(autoCollect: true)
        #expect(c.collectionRequests.isEmpty)
        let snapshot = try c.containerSnapshot(.init(stageID: stage, path: [.node(a.id)]))
        let choices = snapshot.calls.enumerated().map { index, call in WorkflowContainerChoice(call: .init(address: call.address, stepID: call.id), selectedIDs: index == 0 ? ["value"] : []) }
        let submission = try await c.submitContainer(snapshot, choices: choices)
        #expect(c.collectionRequests.count == 1)
        let request = try #require(c.collectionRequests.first)
        let frozen = c.runs
        await c.processCollectionRequests { _ in throw DIssue("controlled folder save failure") }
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

    @Test func containerDisplayEpochsSeparateLayoutDraftAndCollectionFromContent() async throws {
        let (store, engine, c, a, b, stage) = try await containerFixture()
        let beforeA = c.containerDisplayRevision(for: a), beforeB = c.containerDisplayRevision(for: b)
        c.moveNodes([.init(nodeID: a.id, x: 144, y: 288)], target: try #require(c.canvasInsertionTarget()))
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
