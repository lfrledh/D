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

    @Test func cancelledAfterPublicationRetainsOutputAndResumeDoesNotRegenerate() async throws {
        let release = WorkflowSubmitGate()
        let (_, store, engine, c) = try await fixture(release: { await release.wait() })
        c.addExample("text"); let target = try #require(c.graph?.nodes[1].id)
        let work = Task { await c.run(target: target, only: false) }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await release.entered }
        #expect(await release.entered)
        #expect(c.services.activity.current?.phase == "releasing" && c.services.activity.current?.finished == false)
        await c.cancel(); await release.open(); await work.value
        #expect(c.runs.last?.status == .cancelled)
        #expect(c.runs.last?.steps.last?.outputs["output"]?.asset != nil)
        #expect(c.runs.last?.steps.last?.status == .completed)
        #expect(c.services.activity.current?.phase == "completed" && c.services.activity.current?.finished == true)
        #expect(c.savePresentation == "saved")
        #expect(try await store.workflowState().archive?.runs == c.runs)
        #expect(await engine.requests.count == 1)
        await c.resume(runID: try #require(c.runs.last?.id))
        #expect(c.runs.last?.status == .completed)
        #expect(c.savePresentation == "saved")
        #expect(try await store.workflowState().archive?.runs == c.runs)
        #expect(await engine.requests.count == 1)
        try await c.close(); try await store.close()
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
            guard step.status == .running else { throw DIssue("Interrupted export history write") }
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
            throw DIssue("Export recovery must not acquire a model")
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
        await #expect(throws: DIssue.self) { _ = try await retry(UUID()) }
        controller.setDestination(b)
        await #expect(throws: DIssue.self) { _ = try await retry(step) }
        await #expect(throws: DIssue.self) { _ = try await retry(step, legacy: true, bound: false) }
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
        await #expect(throws: DIssue.self) {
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

    @Test func onlyRetryIntentSurvivesInitialSaveFailure() async throws {
        let (_, store, engine, c) = try await fixture()
        c.addExample("text"); let target = try #require(c.graph?.nodes[1].id)
        await c.run(target: target, only: false)
        #expect(await engine.requests.count == 1)
        var fail = true
        c.beforeHistorySave = { if fail { throw DIssue("initial history unavailable") } }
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
            if failHistory && c.runs.last?.status == .cancelled { throw DIssue("cancel history unavailable") }
        }
        let work = Task { await c.run(target: target, only: false) }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await submit.entered }
        #expect(await submit.entered)
        let cancellation = Task { await c.cancel() }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { c.runs.last?.status == .cancelling }
        #expect(c.runs.last?.status == .cancelling)
        await submit.open()
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await release.entered }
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
            try await waitForTestState(.milliseconds(2000), poll: .milliseconds(1), onTimeout: { Issue.record($0) }) { await prepare.entered }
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

    @Test func failedDocumentRewriteRecordRetriesSavingWithoutRepeatingInferenceOrChangingOriginal() async throws {
        let (root, store, engine, _) = try await fixture()
        let failure = WorkflowSaveSwitch()
        let document = try TextDraftDocument(text: "原文 e\u{301}")
        let editor = ProjectTextController(document: document, engine: engine, backendID: "fixture.text",
            recordRewrite: { candidate in
                if failure.fails { throw DIssue("controlled unavailable output") }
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
        let id = try #require(c.runs.first?.id), before = (c.runs.first { $0.id == id }?.planCheckpoint?.records ?? [])
        let gate = WorkflowSaveSwitch()
        c.beforeHistorySave = { if gate.fails { throw DIssue("paused stop save failed") } }
        await c.stopPausedRun(runID: id)
        #expect(c.pendingPausedStopRunID == id && c.hasPendingSaves)
        #expect(c.runs.first?.planCheckpoint?.state == .cancelled && c.runs.first?.status == .cancelled)
        await c.resume(runID: id) // Another legacy entry must not erase unsaved Stop.
        #expect(c.pendingPausedStopRunID == id && c.runs.first?.planCheckpoint?.state == .cancelled)
        await c.retryRunSaving(runID: id) // A second failure must keep the exact terminal intent.
        #expect(c.pendingPausedStopRunID == id && c.runs.first?.planCheckpoint?.state == .cancelled)
        #expect((c.runs.first { $0.id == id }?.planCheckpoint?.records ?? []) == before); #expect(await engine.requests.count == 1)
        gate.fails = false; await c.retryRunSaving(runID: id)
        #expect(c.pendingPausedStopRunID == nil && !c.hasPendingSaves && c.errorMessage == nil)
        c.deactivateAfterClose()
        let reopened = WorkflowController(services: c.services); await reopened.load()
        #expect(reopened.runs.first?.planCheckpoint?.state == .cancelled && reopened.runs.first?.status == .cancelled)
        #expect((reopened.runs.first { $0.id == id }?.planCheckpoint?.records ?? []) == before); #expect(await engine.requests.count == 1)
        try await reopened.close(); try await store.close()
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
                    guard value.count <= maximum else { throw DIssue("fixture capacity") }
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
        await #expect(throws: DIssue.self) {
            _ = try await first.execute(.init(node: first.definition.makeNode(), stepID: UUID(), inputs: input), c.services)
        }
        #expect(try await store.workflowState().archive?.assets.count == 2)
        #expect(await engine.requests.isEmpty); #expect(registry.operation("fixture.missing") == nil)
        try await store.close()
    }


    @Test(arguments: ["switch", "delete", "close", "cancel", "busy", "failure"])
    func textPublicationKeepsSavedAssetWhenTargetBecomesUnavailable(_ change: String) async throws {
        let (_, store, _, c) = try await fixture()
        c.addExample("text")
        let target = try #require(c.canvasInsertionTarget())
        let gate = WorkflowSubmitGate()
        c.afterTextPublication = { await gate.wait(); if change == "failure" { throw DIssue("controlled handoff failure") } }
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
        let malformedID = UUID()
        let malformed = WorkflowExecutionContext(node: record.step.node, stepID: malformedID, inputs: record.step.inputs,
            retryCandidates: [.init(attemptID: malformedID, seed: items[0].seed)], address: record.address, graphID: run.graph.id)
        let existingRequests = await f.engine.requests.count
        try c.services.beginPlan()
        do {
            _ = try await c.services.executeCall(malformed)
            Issue.record("Child attempt reused parent identity")
        } catch let error as DIssue { #expect(error.code == "workflow.issue.candidateCallMismatch") }
        #expect(await f.engine.requests.count == existingRequests)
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
        let original = try #require(c.services.retainedPublicationContext(stepID: record.step.id))
        #expect(original.address == record.address && original.graphID == run.graph.id)
        #expect(original.node == record.step.node && original.inputs == record.step.inputs)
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
        c.beforeHistorySave = { throw DIssue("controlled save status failure") }
        await #expect(throws: (any Error).self) { try await c.saveExplicitEdits() }
        #expect(c.savePresentation == "failed")
        c.beforeHistorySave = {}
        await c.save()
        #expect(c.savePresentation == "saved")
        let persisted = try #require(try await store.workflowState().archive)
        #expect(persisted.graphs == c.graphs)
        try await c.close(); try await store.close()
    }

    @Test func codedOperationFailureSurvivesSaveAndColdReadWithoutTranslatingDiagnosis() async throws {
        let (_, store, engine, _) = try await fixture()
        let definition = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition
        let registry = try WorkflowRegistry(operations: [.init(definition: definition, execute: { _, _ in
            throw DIssue("original fixture failure", code: "container.issue.inputType")
        })])
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: session, registry: registry, resolveModel: { _, _ in throw DIssue("No model in this fixture") })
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
        let frozenSeeds = try requests.map { try $0.input.frozenImage()?.seed }
        #expect(frozenSeeds.allSatisfy { $0 == 42 })
        #expect(c.graph?.nodes.first?.parameters["seed"] == .text("unfinished"))
        try await c.close(); let saved = try #require(try await store.workflowState().archive); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive == saved)
        try await cold.close()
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
                resolveText: { throw DIssue("unexpected") }, resolveImage: { throw DIssue("unexpected") })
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
