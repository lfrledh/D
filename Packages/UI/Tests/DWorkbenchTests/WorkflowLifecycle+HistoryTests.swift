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
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_R51_EXPECT_INK"] != nil))
    func r51CompiledInkAvailabilityAndHistory() async throws {
        let ink = try #require(CompiledImageRegistration.all.first { $0.id == "mnist-ink-f32" })
        let entry = try #require(try ModelCatalog.entries().first { $0.id == ink.id })
        let expected = try #require(ProcessInfo.processInfo.environment["D_R51_EXPECT_INK"].flatMap(Bool.init))
        try #require(ink.offered == expected)
        try await checkImageSupply(operation: #require(entry.workflowProfileID), modelRevision: entry.revision, offered: expected)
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
            throw DIssue("Deciding a historical wait must not resolve a model")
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
        c.beforeHistorySave = { if fail { throw DIssue("controlled derived history failure") } }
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
        c.selectedGraphID = try #require(c.presentationRootGraphID(for: derived.id))
        c.selectedNodeID = nil
        #expect(c.selectedNodeIDs.isEmpty && c.selectedNodeID == nil)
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

    @Test func editsAndGraphSwitchDuringSubmittedModelRunCreateCopyAndKeepOriginalSnapshot() async throws {
        let (_, store, engine, c) = try await fixture()
        let gate = WorkflowSubmitGate(); await engine.suspend(using: gate)
        c.addExample("text"); let original = try #require(c.graph)
        let operation = Task { await c.run(target: original.nodes[1].id, only: false) }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await !engine.requests.isEmpty }
        let submitted = try #require(await engine.requests.first)
        c.setParameter(nodeID: original.nodes[0].id, key: "text", value: .text("new unsent input"))
        let copy = try #require(c.graph)
        #expect(copy.id != original.id)
        #expect(copy.nodes[0].parameters["text"] == .text("new unsent input"))
        c.addExample("template"); let other = try #require(c.graph)
        let active = try #require(c.activePresentationRun)
        #expect(active.graph.id == original.id && active.targetNodeID == original.nodes[1].id)
        #expect(c.canPausePresentation)
        c.selectedGraphID = try #require(c.presentationRootGraphID(for: active.id))
        c.selectedNodeID = nil
        #expect(c.selectedNodeIDs.isEmpty && c.selectedNodeID == nil)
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

    @Test func deliveredResultHistoryFailureDoesNotRepeatInference() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let rewrite = try #require(c.graph?.nodes[1].id)
        var fail = true
        c.beforeHistorySave = {
            if fail && c.runs.last?.steps.last(where: { $0.node.operationID == "d.text.rewrite" })?.status == .completed { throw DIssue("history volume unavailable") }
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
        c.beforeHistorySave = { if fail { throw DIssue("retry manifest failure") } }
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
        if let input = try request.input.frozenImage() { #expect(input.prompt == "studio") }
        else { Issue.record("expected image retry") }
        let recoveredRun = try #require(recovered.runs.first { $0.id == retryID })
        let retried = try #require(recoveredRun.steps.last?.outputs["output"]?.candidates)
        #expect(await engine.requests.count == 5)
        #expect(retried[0].asset == original[0].asset && retried[2].asset == original[2].asset)
        #expect(retried.allSatisfy { $0.asset != nil })
        try await recovered.close(); try await store.close()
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

    @Test func legacyFixedModelCannotBeReplacedOrCleared() async throws {
        let (_, store, _, c) = try await fixture()
        c.modelChoices = [.init(id: "text:fixed", kind: .text, displayName: "Fixed")]
        c.addBlankGraph(name: "Fixed")
        c.addNode(operationID: "d.text.rewrite", modelID: "text:fixed")
        let fixed = try #require(c.modelSelectionTarget())
        #expect(!fixed.canChangeModel && !fixed.canFollowDefault)
        let original = c.graph
        #expect(throws: DIssue.self) { try fixed.validateSelection("text:other") }
        c.bindModel("text:other", to: fixed)
        c.followDefault(fixed)
        #expect(c.graph == original)
        try await c.close(); try await store.close()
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
        c.toggleCollapsed(g.nodes[0].id)
        c.moveNodes([.init(nodeID: g.nodes[0].id, x: 999, y: 999)], target: target)
        #expect(c.canvasInsertionTarget() == nil)
        c.moveNodes([.init(nodeID: g.nodes[0].id, x: 999, y: 999),
                     .init(nodeID: g.nodes[1].id, x: 123, y: 321)], target: target)
        c.copySelected(); if let id = c.selectedNodeID, let target = c.canvasInsertionTarget() { c.deleteNode(id: id, target: target) }; c.addNode(operationID: "d.text.input")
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
        c.moveNodes([.init(nodeID: original.nodes[0].id, x: 700, y: 500)], target: try #require(c.canvasInsertionTarget()))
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

    @Test func publicationHistorySaveFailureRetainsAssetAndRetryDoesNotRepublish() async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text")
        c.beforeHistorySave = { throw DIssue("controlled history write failure") }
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
        // Reusing the step identifier alone must never publish, consume, or relabel a pending result.
        let service = f.controller.services
        let before = await f.destination.snapshot()
        let original = failedRun.draft
        var different = original.node
        different.title += " changed"
        let mismatched: [WorkflowExecutionContext] = [
            .init(node: original.node, stepID: failedRun.id, inputs: ["prompt": .data(.text("wrong owner"))]),
            .init(node: different, stepID: failedRun.id, inputs: original.inputs),
            .init(node: original.node, stepID: failedRun.id, inputs: original.inputs, graphID: UUID()),
            .init(node: original.node, stepID: pending.attemptID, inputs: original.inputs),
        ]
        for bad in mismatched {
            do {
                _ = try await service.retryQuickPublications(bad)
                Issue.record("Mismatched retry consumed the frozen image")
            } catch let issue as DIssue {
                #expect(issue.code == "workflow.issue.candidateSaveOwnerChanged")
            }
            #expect(service.hasPendingSaves)
            #expect(service.retainedCandidates(stepID: failedRun.id) == failedRun.candidates)
            #expect(await f.destination.snapshot() == before)
            #expect(await f.engine.requests.count == 1)
        }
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
        if let input = try request.input.frozenImage() { #expect(input.prompt == "Quick frozen parent prompt") }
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
        let restored = QuickGenerationController(store: reopened) { throw DIssue("Cold saved-result inspection must not acquire a model") }
        await restored.load()
        #expect(restored.state.runs.last == savedRun && restored.pendingSaveRunID == nil)
        await restored.retrySave(); try await restored.prepareForTermination()
        #expect(await reopened.snapshot().assets.count == 2 && f.probe.resolutions == 1)
        #expect(await f.engine.requests.count == 1)
        try await reopened.close(); try await f.source.close()
    }

    @Test func r53CollectedRecipeExecutesFrozenImageAndRejectsSwaps() async throws {
        let f = try await imageRepairFixture(count: 1, installed: true)
        let c = f.controller
        let selected = ModelID(), executable = UUID()
        f.probe.selected = selected
        f.probe.executable = executable
        let q = QuickGenerationController(store: f.destination) { c.services }
        await q.load()
        q.select(operationID: "d.image.generate", modelID: WorkflowLifecycleTests.installedImageIdentity)
        let id = try #require(q.draft?.id)
        q.setParameter("promptText", value: .text("Bridge, at dusk"), draftID: id)
        q.setParameter("seed", value: .text("730"), draftID: id)
        q.setAttempts(2, draftID: id)
        q.start(); await q.waitForCompletion()
        let run = try #require(q.state.runs.last)
        let ref = try #require(run.candidates.first?.asset)
        let recorded = try #require(await f.engine.requests.first)
        guard case .declared(let wire) = recorded.input else { Issue.record("Installed image bypassed its schema"); return }
        #expect(wire.task == .image && wire.modelID == "flux2-klein-4b-q8")
        #expect(recorded.model.installationID == executable && wire.seed == 730)
        let mismatched = WorkflowModelBinding(identity: WorkflowLifecycleTests.installedImageIdentity,
            reference: recorded.model, backendID: "fixture.r51", installationID: selected,
            imageRecipe: .klein(capability: .scalableKlein4B))
        let preserved = try #require(try recorded.input.frozenImage())
        #expect(throws: DIssue.self) { try mismatched.imageInput(preserved, directory: wire.outputDirectory) }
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
                    throw DIssue("audit one history write failure")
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
                if !failFinalWrite || c.runs.last?.status == .failed { throw DIssue("DHA repeated history write", code: "workflow.status.pendingSave") }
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
            c.beforeHistorySave = { throw DIssue("DHA nested history write") }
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
        let seeds: [UInt64] = try requests.compactMap { try $0.input.frozenImage()?.seed }
        #expect(seeds == [42, 43, 43])
        try await c.close(); let saved = try #require(try await store.workflowState().archive); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive == saved)
        try await cold.close()
    }
}
