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
    @Test func queuedTimeNeverCountsAsProcessing() throws {
        let state = WorkflowCallActivityState()
        let node = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        let id = UUID(), previous = UUID()
        let now = ProcessInfo.processInfo.systemUptime
        state.begin(.init(node: node, stepID: UUID(), inputs: [:]), waitsForAdmission: true)
        state.beginRequest(id)
        state.observe(.init(activeRunID: previous, phase: nil, queuedRunIDs: [id], state: .releasing,
                            admittedUptime: now - 30), requestID: id)
        state.update()
        #expect(state.current?.elapsedSeconds == 0)
        state.observe(.init(activeRunID: id, phase: nil, queuedRunIDs: [], phaseCode: "awaitingLowMemoryDecision"), requestID: id)
        #expect(state.current?.elapsedSeconds == 0)
        state.observe(.init(activeRunID: id, phase: nil, queuedRunIDs: [], state: .generating,
                            admittedUptime: now - 2), requestID: id)
        let elapsed = try #require(state.current?.elapsedSeconds)
        #expect(elapsed >= 2 && elapsed < 30)
        state.admitted(now - 100, requestID: id)
        #expect(state.current?.elapsedSeconds == elapsed)
        state.settle(requestID: id)
        let stopped = try #require(state.current?.elapsedSeconds)
        state.admitted(now - 100, requestID: id)
        state.update()
        #expect(state.current?.elapsedSeconds == stopped)
        state.beginRequest(id)
        state.update(phase: "releasing")
        state.observe(.init(activeRunID: id, phase: nil, queuedRunIDs: [],
                            admittedUptime: now - 1), requestID: id)
        state.settle(requestID: id)
        let retried = try #require(state.current?.elapsedSeconds)
        #expect(retried >= stopped + 0.9 && retried < stopped + 30)
        state.beginRequest(id)
        state.admitted(now - 10, requestID: id)
        state.settle(requestID: id, rejected: true)
        #expect(state.current?.elapsedSeconds == retried)
        state.end(phase: "completed")
        state.admitted(now - 100, requestID: id)
        #expect(state.current?.finished == true)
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
        } catch let issue as DIssue {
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
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await !engine.requests.isEmpty }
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
            throw DIssue("Child was not interrupted")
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
            defaultIdentity: { _ in "unavailable" }, resolveText: { throw DIssue("unexpected") },
            resolveImage: { throw DIssue("unexpected") }))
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
                await #expect(throws: DIssue.self) { _ = try await export(b) }
                try #require(try FileManager.default.contentsOfDirectory(atPath: b.path).isEmpty)
                let receipt = try await export(a)
                try #require(receipt.id == token && !receipt.names.isEmpty)
            } else {
                try FileManager.default.createDirectory(at: a, withIntermediateDirectories: false)
                _ = try await export(a)
                try Data("\(getpid()) \(action)".utf8).write(to: base.appendingPathComponent("checkpoint"), options: .withoutOverwriting)
                try await Task.sleep(for: .seconds(10))
                throw DIssue("Child was not interrupted")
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
                    throw DIssue("Child was not interrupted")
                })
            Issue.record("Checkpoint not reached")
        default: throw DIssue("Unexpected child action")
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
}
