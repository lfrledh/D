import DInference
import CryptoKit
import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

extension QuickGenerationTests {
    @Test func projectDraftAppendPreservesExistingDraftAndColdReadsRawInput() async throws {
        let (store, _, quick, _) = try await fixture()
        quick.select(operationID: "d.video.generate", modelID: "video:fixture")
        let prior = try #require(quick.draft)
        let source = VideoCreationDraft(prompt: "Boat", widthText: "83x", fpsNumeratorText: "30000",
            fpsDenominatorText: "1001", seedText: "unfinished", memoryBudgetMiBText: "1537")
        let transferred = try QuickProjectDraftTransfer.video(source, modelID: "video:fixture", title: "Saved document")
        let id = try quick.appendProjectDraft(transferred)
        #expect(id != prior.id && id != transferred.id)
        #expect(quick.draft?.node.id != transferred.node.id)
        #expect(quick.state.drafts.first { $0.id == prior.id } == prior)
        #expect(quick.draft?.fieldText["width"] == "83x")
        #expect(!quick.canStart && quick.state.runs.isEmpty)
        try await quick.flush()
        let reopened = QuickGenerationController(store: store) { throw DIssue("No inference") }
        await reopened.load()
        #expect(reopened.draft == quick.draft && reopened.state.drafts.contains(prior))
        #expect(reopened.state.runs.isEmpty)
    }

    @Test func oldQuickSamplingRestoresAbsentKeysAndRawValuesAfterReopen() async throws {
        let (store, _, quick, _) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:fixture")
        let draft = try #require(quick.draft)
        try await quick.flush()

        var legacy = try await store.quickCreationState()
        let index = try #require(legacy.drafts.firstIndex { $0.id == draft.id })
        let oldValues: [String: WorkflowScalar] = ["temperature": .decimal(0.7), "topP": .decimal(0.95)]
        let oldText = ["temperature": "0.700"]
        for key in WorkflowTextSampling.keys {
            legacy.drafts[index].node.parameters[key] = oldValues[key]
            legacy.drafts[index].fieldText[key] = oldText[key]
        }
        legacy.drafts[index].fieldText["maximumOutputTokens"] = "256"
        try await store.saveQuickCreationState(legacy, expectedRevision: legacy.revision)
        let editor = QuickGenerationController(store: store) { throw DIssue("No inference") }
        await editor.load()
        let original = try #require(editor.draft)
        let recommended = try #require(WorkflowTextSampling.recommended(operationID: original.node.operationID, thinking: true))
        #expect(editor.replaceSampling(recommended, fieldText: [:], draftID: original.id, nodeID: original.node.id))
        try await editor.flush()
        let applied = try #require(editor.draft)
        #expect(applied.node.parameters.filter { WorkflowTextSampling.keys.contains($0.key) } == recommended)
        #expect(applied.fieldText["maximumOutputTokens"] == "256")

        #expect(editor.replaceSampling(oldValues, fieldText: oldText, draftID: original.id, nodeID: original.node.id))
        try await editor.flush()
        let reopened = QuickGenerationController(store: store) { throw DIssue("No inference") }
        await reopened.load()
        #expect(reopened.draft == original)
        #expect(reopened.state.runs == legacy.runs)
    }

    @Test func inputActivityBlocksCloseAndLateCommitAfterOwnerStopsAdmitting() async throws {
        let (store, _, _, canvas) = try await fixture()
        var allowed = true
        let quick = QuickGenerationController(store: store, allowsSubmission: { allowed }) { throw DIssue("Never generate") }
        await quick.load(); quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "fixture")
        let draft = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let ref = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "source", operationID: "d.asset.import").record.reference
        let activity = try quick.beginInputActivity()
        #expect(quick.isImporting)
        await #expect(throws: (any Error).self) { try await quick.prepareForTermination() }
        allowed = false
        #expect(throws: (any Error).self) { try quick.beginInputActivity() }
        #expect(throws: (any Error).self) {
            try quick.commitImportedAssets([ref], port: port, draftID: draft.id,
                expectedNode: draft.node, expectedInputs: draft.inputs)
        }
        #expect(quick.draft == draft)
        allowed = true
        try quick.checkInputActivity(activity)
        var drained = false, entered = false
        let stopping = Task { entered = true; await quick.cancel(); drained = true }
        while !entered { await Task.yield() }
        stopping.cancel() // Cancellation of the close waiter must still drain without a busy loop.
        #expect(quick.isImporting && !drained)
        #expect(throws: (any Error).self) { try quick.checkInputActivity(activity) }
        quick.endInputActivity(activity)
        await stopping.value
        #expect(drained && !quick.isImporting)
        try await quick.prepareForTermination()
        #expect(try await store.workflowData(ref) == imageData())
        try await canvas.close(); try await store.close()
    }

    @Test func admittedImportCanFinishWhileCloseWaitsOrUserKeepsProjectOpen() async throws {
        let (store, _, _, canvas) = try await fixture()
        var admitsNew = true
        let quick = QuickGenerationController(store: store, allowsSubmission: { admitsNew }) { throw DIssue("Never generate") }
        await quick.load(); quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "fixture")
        let draft = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let ref = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "source", operationID: "d.asset.import").record.reference
        let activity = try quick.beginInputActivity()
        admitsNew = false // A close decision is visible; neither wait nor keep-open means cancel.
        #expect(throws: (any Error).self) { try quick.beginInputActivity() }
        try quick.checkInputActivity(activity)
        admitsNew = true // User keeps the owner open; the existing import is still valid.
        try quick.checkInputActivity(activity)
        admitsNew = false // The wait-for-completion branch must still publish the accepted input.
        var waitEntered = false, drained = false
        let waiting = Task { waitEntered = true; await quick.waitForCompletion(); drained = true }
        while !waitEntered { await Task.yield() }
        #expect(!drained)
        try quick.commitImportedAssets([ref], port: port, draftID: draft.id,
            expectedNode: draft.node, expectedInputs: draft.inputs, admittedActivity: activity)
        let bound = try port.resolveAssets(#require(quick.draft?.inputs[port.id]))
        #expect(bound == [ref])
        quick.endInputActivity(activity)
        await waiting.value
        #expect(drained)
        #expect(try await store.workflowData(ref) == imageData())
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    // A is already the canonical draft for this model. Returning automatic B used
    // to reject a missing key or switch back to A when the picker supplied its ID.
    @Test func r5AutomaticCanvasDraftBindsInPlaceAfterReopen() async throws {
        let identity = "image:" + (try ModelCatalog.flux2()).revision
        let operation = "d.image.generate"
        let (store, engine, quick, canvas) = try await fixture()
        try #require(quick.select(operationID: operation, modelID: identity))
        let id = try #require(quick.draft?.id)
        let png = try PNGFixture.png()
        let asset = try await store.importWorkflowPNG(png, name: "A").record.reference
        quick.setParameter("promptText", value: .text("A"), draftID: id)
        quick.setInput("ref", value: .asset(asset), draftID: id)
        let a = try #require(quick.draft)
        canvas.addNode(operationID: operation)
        let initial = try #require(canvas.modelSelectionTarget())
        canvas.bindModel(identity, to: initial)
        let fixed = try #require(canvas.modelSelectionTarget())
        try #require(fixed.canFollowDefault)
        canvas.followDefault(fixed)
        canvas.setParameter(nodeID: fixed.nodeID, key: "promptText", value: .text("B"))
        canvas.setParameter(nodeID: fixed.nodeID, key: "referenceAutoFit", value: .flag(true))
        canvas.setParameter(nodeID: fixed.nodeID, key: "count", value: .integer(3))
        let node = try #require(canvas.selectedNode)
        try #require(node.parameters["modelID"] == .text(""))
        try #require(quick.useSettings(node))
        #expect(canvas.selectedNode == node)
        let pendingID = try #require(quick.draft?.id)
        #expect(!quick.canStart && pendingID != a.id)
        quick.setFieldText("width", text: "0768", draftID: pendingID)
        let pending = try #require(quick.draft)
        #expect(pending.attempts == 3 && pending.inputs.isEmpty)
        #expect(pending.node.parameters["promptText"] == .text("B"))
        #expect(pending.node.parameters["referenceAutoFit"] == .flag(true))
        #expect(pending.node.parameters["count"] == .integer(1))
        #expect(pending.fieldText["width"] == "0768")
        try await quick.flush(); try await canvas.close(); try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = QuickGenerationController(store: reopened) { throw DIssue("No inference") }
        await restored.load()
        #expect(restored.draft == pending)
        let before = restored.state
        #expect(!restored.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev"))
        #expect(restored.state == before)
        try #require(restored.select(operationID: operation, modelID: identity))
        var expected = pending
        expected.node.parameters["modelID"] = .text(identity)
        #expect(restored.draft == expected)
        #expect(restored.state.drafts.count == before.drafts.count)
        #expect(restored.state.drafts.contains(a) && restored.state.runs.isEmpty)
        try restored.resumeMediaDraft(a)
        #expect(restored.draft == a)
        #expect(await engine.requests.isEmpty)
        try await restored.flush(); try await reopened.close()
    }

    @Test func sharedModelDefinitionAndOrderedQuickInputsSurviveReopen() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let operation = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition)
        quick.select(operationID: operation.id, modelID: "fixture:ordered")
        quick.setParameter("loadingStrategy", value: .text("ssdLayered"), draftID: try #require(quick.draft?.id))
        let draft = try #require(quick.draft)
        #expect(quick.definition == WorkflowRegistry.standard.definition(for: draft.node))
        let port = try #require(quick.definition?.inputs.first(where: { $0.assetListKind == .image }))
        let png = try imageData()
        let a = try await store.publishWorkflowAsset(data: png, mediaType: "image/png", metadata: .init(width: 2, height: 2), name: "first",
            operationID: "d.asset.import").record.reference
        let b = try await store.publishWorkflowAsset(data: png, mediaType: "image/png", metadata: .init(width: 2, height: 2), name: "second",
            operationID: "d.asset.import").record.reference
        try quick.commitImportedAssets([a, b], port: port, draftID: draft.id,
                                       expectedNode: draft.node, expectedInputs: draft.inputs)
        let firstItems = try quick.inputAssetItems(port: port, draftID: draft.id)
        #expect(try port.resolveAssets(#require(quick.draft?.inputs[port.id])) == [a, b])
        try quick.moveInputAsset(firstItems[1].id, by: -1, port: port, draftID: draft.id)
        let reordered = try quick.inputAssetItems(port: port, draftID: draft.id)
        #expect(reordered == [firstItems[1], firstItems[0]])
        try quick.removeInputAsset(firstItems[0].id, port: port, draftID: draft.id)
        #expect(try port.resolveAssets(#require(quick.draft?.inputs[port.id])) == [b])
        #expect(try quick.inputAssetItems(port: port, draftID: draft.id) == [firstItems[1]])
        try await quick.flush()
        let saved = quick.state
        try await Task.sleep(for: .milliseconds(400))
        #expect(quick.state == saved) // Explicit save drains the scheduled debounce.
        #expect(await engine.requests.isEmpty)
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = QuickGenerationController(store: reopened) { throw DIssue("must not execute") }
        await restored.load()
        #expect(restored.state == saved)
        #expect(restored.draft?.node.parameters["loadingStrategy"] == .text("ssdLayered"))
        #expect(try restored.inputAssetItems(port: port, draftID: draft.id) == [firstItems[1]])
        try restored.removeInputAsset(firstItems[1].id, port: port, draftID: draft.id)
        #expect(restored.draft?.inputs[port.id] == nil)
        #expect(await engine.requests.isEmpty)
        try await restored.flush(); try await reopened.close()
    }

    @Test func newImageAndLanguageRoutesKeepQuickCandidateAndJSONControls() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        for route in [WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38] {
            quick.select(operationID: route, modelID: "text:" + route)
            #expect(quick.draft?.node.parameters["outputMode"] == .text("text"))
            #expect(quick.definition?.fields.contains(where: { $0.id == "outputMode" }) == true)
        }
        quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        #expect(quick.draft?.node.parameters["count"] == .integer(1))
        var node = try #require(quick.draft?.node)
        node.parameters["count"] = .integer(3)
        let image = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "settings source", operationID: "d.asset.import").record.reference
        let sources: [String: WorkflowValue] = ["ref": .data(.list(element: .asset(.image),
            items: [.init(id: "source", value: .asset(image))]))]
        quick.useSettings(node, inputs: sources)
        #expect(quick.draft?.attempts == 3)
        #expect(quick.draft?.node.parameters["count"] == .integer(1))
        #expect(quick.draft?.inputs == sources)
        node.parameters["count"] = .integer(9)
        quick.useSettings(node)
        #expect(quick.draft?.attempts == 3)
        #expect(quick.draft?.inputs == sources)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func perModelDraftsRawNumericInputAndReopen() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let a = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text("中文 👩🏽‍🎨 e\u{301}"), draftID: a)
        quick.setFieldText("maximumOutputTokens", text: "1-", draftID: a)
        #expect(!quick.canStart)
        quick.select(operationID: "d.model.language", modelID: "text:B")
        quick.setParameter("task", value: .text("B"), draftID: try #require(quick.draft?.id))
        quick.select(operationID: "d.model.language", modelID: "text:A")
        #expect(quick.draft?.node.parameters["task"] == .text("中文 👩🏽‍🎨 e\u{301}"))
        #expect(quick.draft?.fieldText["maximumOutputTokens"] == "1-")
        quick.start(); await quick.waitForCompletion(); #expect(await engine.requests.isEmpty)
        quick.setFieldText("maximumOutputTokens", text: "24", draftID: a)
        #expect(quick.canStart)
        try await quick.flush()
        let expected = quick.state
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.quickCreationState() == expected)
        try await reopened.close()
    }

    @Test func switchingDraftDuringGenerationDoesNotReassignPublishedResult() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let captured = try #require(quick.draft)
        quick.start()
        quick.select(operationID: "d.model.language", modelID: "text:B")
        await quick.waitForCompletion()
        let result = try #require(quick.state.runs.last)
        #expect(result.status == .completed)
        #expect(result.draft == captured)
        #expect(quick.visibleRuns.isEmpty)
        #expect(await engine.requests.count == 1)
        #expect(result.outputs["output"]?.datum?.text == "测试结果 👩🏽‍🎨 e\u{301}")
        quick.select(operationID: "d.model.language", modelID: "text:A")
        #expect(quick.visibleRuns.count == 1)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func immediateStopIsBoundToOneAttemptAndCannotCancelItsRetry() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.setAttempts(3, draftID: try #require(quick.draft?.id))
        quick.start()
        let id = try #require(quick.activeRunID)
        #expect(quick.requestStop(for: id))
        #expect(quick.isRunning && quick.isCancelling && !quick.canStart)
        #expect(quick.progressPresentation?.code == "quick.cancelling")
        #expect(!quick.requestStop(for: id))
        await quick.cancel()
        #expect(await engine.requests.isEmpty)
        #expect(quick.state.runs.map(\.id) == [id] && quick.state.runs.first?.status == .cancelled)
        #expect(!quick.isCancelling && !quick.isRunning)
        quick.retryAttempt(id)
        #expect(quick.activeRunID != nil && quick.activeRunID != id)
        #expect(!quick.requestStop(for: id))
        #expect(!quick.isCancelling && quick.progressPresentation?.code == "quick.savingInputs")
        await quick.waitForCompletion()
        #expect(await engine.requests.count == 1)
        #expect(quick.state.runs.map(\.status) == [.cancelled, .completed])
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func retryKeepsFailedAttemptInputsAndStructuredResultDoesNotRun() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let captured = try #require(quick.draft)
        quick.start(); await quick.cancel()
        let failed = try #require(quick.state.runs.last)
        quick.setParameter("task", value: .text("下一次不同输入"), draftID: captured.id)
        quick.retryAttempt(failed.id); await quick.waitForCompletion()
        let retried = try #require(quick.state.runs.last)
        #expect(retried.retryOf == failed.id && retried.id != failed.id)
        #expect(quick.retryUnavailableReason(failed) == nil)
        #expect(quick.retryUnavailableReason(retried) == .completed && !quick.canRetry(retried))
        #expect(retried.draft.node == captured.node)
        #expect(quick.state.runs.first == failed)
        let calls = await engine.requests.count
        #expect(calls == 1)
        canvas.addBlankGraph()
        let value = WorkflowDatum.record(schema: [.init("标题", .text)], fields: ["标题": .text("雨后 👩🏽‍🎨")])
        try await canvas.insertQuickValue(value, target: try #require(canvas.canvasInsertionTarget()))
        #expect(canvas.graph?.nodes.last?.dataConfiguration?.value == value)
        #expect(await engine.requests.count == calls)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    // S07: an unknown retained operation used to initiate a fresh copy from a live source.
    @Test func r5UnknownRetainedOperationCannotPublish() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let output = try await source.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        let forged = WorkflowController.CollectionReceipt.failed(action, DIssue("Unknown"), copyRetained: true)
        if case .saved = await forged.retryCollection(in: canvas, from: source, isCurrent: { true }) {
            Issue.record("Unregistered operation created a new copy")
        }
        #expect(await destination.snapshot() == target)
        #expect(canvas.graphs.isEmpty && !canvas.canUndoCollection)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    // Legacy origin labels alone cannot vouch for the destination's bytes or request.
    @Test func r5LegacyCopyMarkersCannotAuthorizeDifferentContent() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let output = try await source.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let reference = output.record.reference
        _ = try await destination.publishWorkflowAsset(data: Data("different".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.asset.explicit-copy", details: [
                "copiedFromProject": reference.projectID.uuidString, "copiedFromVersion": reference.version.uuidString,
                "copiedFromSHA256": reference.sha256, "sourceOperation": output.record.operationID
            ], assetID: reference.assetID)
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: reference)
        let result = await canvas.collectResult(action, from: source, isCurrent: { true })
        guard case .failed(_, _, false) = result else { Issue.record("Unverified historical copy admitted"); return }
        #expect(await destination.snapshot() == target)
        #expect(!canvas.canUndoCollection && canvas.graphs.isEmpty)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    @Test func successiveTransfersKeepTheFirstGroupVisibleAndPreserveExplicitDrops() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.setInput("content", value: .data(.text("rain")), draftID: try #require(quick.draft?.id))
        canvas.addBlankGraph()
        let draft = try #require(quick.draft)
        func current() throws -> WorkflowCanvasInsertionTarget { try #require(canvas.canvasInsertionTarget()) }
        try await canvas.insertQuickSettings(draft, target: current())
        let initial = try #require(canvas.graph?.layout)
        try #require(initial.count == 2)
        try await canvas.insertQuickSettings(draft, target: current())
        let both = try #require(canvas.graph)
        try #require(both.layout.count == 4)
        #expect(Array(both.layout.prefix(2)) == initial)
        #expect(both.connections.count == 2)
        for old in initial {
            for added in both.layout.suffix(2) {
                #expect(abs(added.x - old.x) >= 240 || abs(added.y - old.y) >= 200)
            }
        }
        try await canvas.insertQuickValue(.text("a value"), target: current())
        let item = try await store.publishWorkflowAsset(data: Data("art".utf8), mediaType: "text/plain",
            name: "art", operationID: "d.asset.import")
        try await canvas.insertQuickResult(item.record.reference, target: current())
        let layouts = try #require(canvas.graph?.layout)
        #expect(Set(layouts.map { "\($0.x),\($0.y)" }).count == 6)
        try await canvas.insertQuickResult(item.record.reference, target: current(), x: 80, y: 100)
        #expect(canvas.graph?.layout.last?.x == 80)
        #expect(canvas.graph?.layout.last?.y == 100)
        var sample = try #require(canvas.graph)
        let last = try #require(sample.nodes.last)
        sample.nodes = [last]
        sample.layout = []
        func top() -> Double {
            sample.insertionY(left: -40, right: 200, registry: canvas.registry, tools: [])
        }
        #expect(top() == 514) // Older graph without coordinates. Default centre y=130.
        sample.layout = [.init(nodeID: last.id, x: 500, y: 100, width: 1000, height: 720)]
        #expect(top() == 844)
        sample.layout[0].x = 1200
        #expect(top() == 100)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func copiedSettingsAndResultDoNotRunAndStaleTargetRejected() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.setInput("content", value: .data(.text("原文 e\u{301}")), draftID: try #require(quick.draft?.id))
        canvas.addBlankGraph()
        let target = try #require(canvas.canvasInsertionTarget())
        let draft = try #require(quick.draft)
        try await canvas.insertQuickSettings(draft, target: target)
        #expect(canvas.graph?.nodes.count == 2)
        #expect(canvas.graph?.connections.count == 1)
        #expect(canvas.graph?.nodes.first?.parameters == draft.node.parameters)
        #expect(await engine.requests.isEmpty)
        await #expect(throws: (any Error).self) { try await canvas.insertQuickSettings(draft, target: target) }
        #expect(canvas.graph?.nodes.count == 2)
        let asset = try await store.publishWorkflowAsset(data: Data("独立结果".utf8), mediaType: "text/plain", name: "结果", operationID: "d.asset.import")
        let current = try #require(canvas.canvasInsertionTarget())
        try await canvas.insertQuickResult(asset.record.reference, target: current)
        #expect(canvas.graph?.nodes.count == 3)
        #expect(canvas.graph?.nodes.last?.assetReference == asset.record.reference)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func unfinishedMelodyTransfersToCanvasWithoutExecution() async throws {
        let route = try #require(DeclaredModel.routes.first { $0.acceptsScoreSources && $0.model.offered })
        var grid = try #require(route.model.initialMelody)
        grid.draftLyrics = ""
        let op = try #require(WorkflowRegistry.standard.operation(route.id))
        var node = op.definition.makeNode()
        node.parameters["notes"] = .text(String(decoding: try JSONEncoder().encode(grid), as: UTF8.self))
        let draft = QuickDraft(id: UUID().uuidString, node: node)
        let (store, engine, quick, canvas) = try await fixture()
        canvas.addBlankGraph()
        let target = try #require(canvas.canvasInsertionTarget())
        try await canvas.insertQuickSettings(draft, target: target)
        #expect(await engine.requests.isEmpty)
        try await quick.flush()
        try await canvas.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let archive = try #require(try await reopened.workflowState().archive)
        let saved = try #require(archive.graphs.flatMap { $0.nodes }.first { $0.operationID == route.id })
        #expect(saved.parameters == node.parameters)
        let issue = WorkflowRegistry.standard.connectionIssue(for: saved, present: [], owner: saved.id, tools: [])
        #expect(issue?.code == "melody.unreadable")
        try await reopened.close()
    }

    @Test func historicalEstimateKeepsItsWireShapeAfterQuickEditAndReopen() async throws {
        let (store, _, quick, _) = try await fixture()
        try await quick.flush()
        let draft = try #require(quick.draft)
        let request = InferenceRequest(model: .init(directory: store.rootURL), input: .text(.init(prompt: "test")))
        var record = InferenceExecutionRecord(request: request,
            backend: .init(id: "test", version: "1", capabilities: [.textGeneration]), budget: 100)
        record.preferredEstimate = .init(peakBytes: 80)
        var run = QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: .failed,
                                 outputs: [:], candidates: [], issue: nil)
        run.executionRecords = [record]
        var state = quick.state
        state.runs = [run]
        let bytes = try JSONEncoder().encode(state)
        let text = String(decoding: bytes, as: UTF8.self)
        let legacy = text.replacingOccurrences(of: #","safetyMarginBytes":0"#, with: "")
            .replacingOccurrences(of: #""safetyMarginBytes":0,"#, with: "")
        #expect(legacy != text)
        let root = store.rootURL
        let file = root.appendingPathComponent("quick-creation.json")
        try await store.close()
        try Data(legacy.utf8).write(to: file)
        let reopened = try await ProjectStore.open(at: root)
        let loaded = try await reopened.loadQuickCreationStateForWriting()
        #expect(loaded.state.runs == [run])
        var edited = loaded.state
        edited.textPresentation = .single
        _ = try await reopened.saveQuickCreationState(edited, expectedRevision: loaded.state.revision,
                                                       token: loaded.token, afterPublication: nil)
        try await reopened.close()
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(!saved.contains("safetyMarginBytes"))
        let cold = try await ProjectStore.open(at: root)
        let restored = try await cold.quickCreationState()
        #expect(restored.textPresentation == .single && restored.runs == [run])
        try await cold.close()
    }

    @Test(arguments: [false, true])
    func readonlyInspectionNeverReauthorizesLegacyQuickWriter(useBackup: Bool) async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let loaded = try await store.quickCreationState()
        var external = loaded; external.textPresentation = .single
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(external)
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        try bytes.write(to: file)
        if useBackup {
            let plan = try await store.backupPlan()
            #expect(plan.files.first { $0.relativePath == "quick-creation.json" }?.data == bytes)
        } else {
            #expect(try await store.quickCreationState() == external)
        }
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(loaded, expectedRevision: loaded.revision)
        }
        #expect(try Data(contentsOf: file) == bytes)
        try await canvas.close(); try await store.close()
    }

    @Test func twoLoadedControllersCannotSaveEachOthersRevision() async throws {
        let (store, _, first, canvas) = try await fixture()
        try await first.flush()
        let second = QuickGenerationController(store: store) { throw DIssue("No execution") }
        await second.load()
        first.setParameter("task", value: .text("first writer"), draftID: try #require(first.draft?.id))
        try await first.flush()
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let bytes = try Data(contentsOf: file)
        second.setParameter("task", value: .text("second local draft"), draftID: try #require(second.draft?.id))
        await #expect(throws: ProjectStoreError.externalModification) { try await second.flush() }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(second.draft?.node.parameters["task"] == .text("second local draft"))
        try await canvas.close(); try await store.close()
    }

    @Test func directQuickSaveWithoutReadCannotAdoptAnExistingFile() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let initial = quick.state
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let bytes = try Data(contentsOf: file)
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        // Even backup before the first direct save must not initialize its baseline.
        _ = try await reopened.backupPlan()
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await reopened.saveQuickCreationState(initial, expectedRevision: initial.revision)
        }
        #expect(try Data(contentsOf: file) == bytes)
        let read = try await reopened.quickCreationState()
        #expect(try await reopened.saveQuickCreationState(read, expectedRevision: read.revision) == read.revision + 1)
        try await reopened.close()
    }

    // A retained run owns the old operation|model ID even after its draft leaves.
    @Test func r5ReselectAfterDraftArchiveKeepsResultsSeparate() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let old = try #require(quick.draft)
        quick.start()
        await quick.waitForCompletion()
        let run = try #require(quick.visibleRuns.first)
        try #require(run.status == .completed)
        let root = store.rootURL.deletingLastPathComponent()
        try await quick.archiveDraft(old, to: root.appendingPathComponent("original.dbackup")) { true }
        try #require(quick.state.drafts.isEmpty)
        try #require(quick.select(operationID: old.node.operationID, modelID: "text:A"))
        let replacement = try #require(quick.draft)
        #expect(replacement.id != old.id)
        #expect(quick.visibleRuns.isEmpty)
        #expect(quick.state.runs == [run])
        quick.setParameter("task", value: .text("第二稿"), draftID: replacement.id)
        try await quick.flush()
        try await canvas.close()
        try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let next = QuickGenerationController(store: reopened) { throw DIssue("No inference") }
        await next.load()
        try #require(next.select(operationID: old.node.operationID, modelID: "text:A"))
        #expect(next.draft?.id == replacement.id)
        #expect(next.draft?.node.parameters["task"] == .text("第二稿"))
        #expect(next.state.drafts.count == 1 && next.visibleRuns.isEmpty)
        #expect(next.removedDraftRuns == [run])
        #expect(next.state.runs == [run])
        try await next.flush()
        // Removing the last old run must not recreate the original model slot.
        try await next.archiveRun(run.id, to: root.appendingPathComponent("history.dbackup")) { true }
        try #require(next.state.runs.isEmpty)
        #expect(next.removedDraftRuns.isEmpty)
        try #require(next.select(operationID: old.node.operationID, modelID: "text:A"))
        #expect(next.draft?.id == replacement.id && next.state.drafts.count == 1)
        #expect(await engine.requests.count == 1)
        try await next.flush()
        try await reopened.close()
    }

    // S05: attach a PNG, never generate, restore a one-draft backup. A plan
    // which only walks runs can verify successfully but omit the sole input.
    @Test func r5UnrunDraftBackupRestoresItsOwnAttachment() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        try #require(quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "fixture"))
        try await quick.flush()
        let original = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let bytes = try imageData()
        let parent = try await store.publishWorkflowAsset(data: bytes, mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "source", operationID: "d.asset.import").record.reference
        let ref = try await store.publishWorkflowAsset(data: bytes, mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "draft", parents: [parent], operationID: "d.asset.import").record.reference
        _ = try await store.publishWorkflowAsset(data: bytes, mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "unrelated", operationID: "d.asset.import")
        let loaded = try await store.loadQuickCreationStateForWriting()
        var draft = original
        draft.inputs[port.id] = .data(.list(element: .asset(.image), items: [.init(value: .asset(ref))]))
        draft.inputs["content"] = .data(.text("未生成 e\u{301}"))
        draft.fieldText["temperature"] = "0."
        var isolated = QuickCreationState()
        isolated.drafts = [draft]
        isolated.selectedDraftID = draft.id
        let plan = try await store.quickRunBackupPlan(isolated, token: loaded.token)
        let root = store.rootURL.deletingLastPathComponent()
        let backup = root.appendingPathComponent("draft.dbackup")
        let receipt = try await ProjectBackup.create(plan, at: backup)
        try await ProjectBackup.verifyRecovery(at: backup, id: receipt.id, plan: plan)
        let target = root.appendingPathComponent("draft.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: target)
        let copy = try await ProjectStore.open(at: target)
        #expect(try await copy.quickCreationState().drafts == [draft])
        let assets = await copy.snapshot().assets
        #expect(Set(assets.map(\.id)) == [ref.assetID, parent.assetID])
        #expect(try await copy.workflowData(parent) == bytes)
        #expect(try await copy.workflowData(ref) == bytes)
        #expect(await engine.requests.isEmpty)
        try await copy.close(); try await canvas.close(); try await store.close()
    }

    // A project copy has a UUID, so the model picker cannot reach its history.
    @Test func r5RemovedCopyHistorySurvivesReopenWithoutRefillingDrafts() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let original = try #require(quick.draft)
        quick.start()
        await quick.waitForCompletion()
        let first = try #require(quick.visibleRuns.first)
        let id = try quick.appendProjectDraft(original)
        quick.setParameter("task", value: .text("副本"), draftID: id)
        let copy = try #require(quick.draft)
        quick.start()
        await quick.waitForCompletion()
        let second = try #require(quick.visibleRuns.first)
        try #require(second.draft.id == id && second.status == .completed)
        let root = store.rootURL.deletingLastPathComponent()
        try await quick.archiveDraft(copy, to: root.appendingPathComponent("copy.dbackup")) { true }
        #expect(quick.visibleRuns == [first])
        #expect(quick.removedDraftRuns == [second])
        try await quick.archiveDraft(original, to: root.appendingPathComponent("original.dbackup")) { true }
        try await canvas.close()
        try await store.close()

        let reopened = try await ProjectStore.open(at: store.rootURL)
        let next = QuickGenerationController(store: reopened) { throw DIssue("No inference") }
        await next.load()
        #expect(next.draft == nil && next.visibleRuns.isEmpty)
        #expect(next.removedDraftRuns == [second, first])
        next.selectCategory(.image)
        #expect(next.removedDraftRuns.isEmpty)
        next.selectCategory(.text)
        #expect(next.removedDraftRuns == [second, first])
        #expect(next.state.drafts.isEmpty && next.state.runs == [first, second])
        #expect(await engine.requests.count == 2)
        try await next.flush()
        try await reopened.close()
    }

    @Test func archiveHistoryChecksBackupBeforeSelectiveRemoval() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.start(); await quick.waitForCompletion()
        let selected = try #require(quick.state.runs.first)
        let root = store.rootURL.deletingLastPathComponent()
        try await quick.archiveRun(selected.id, to: root.appendingPathComponent("keep.dbackup")) { false }
        #expect(quick.state.runs.first == selected)
        let backup = root.appendingPathComponent("remove.dbackup")
        try await quick.archiveRun(selected.id, to: backup) { true }
        #expect(try await store.quickCreationState().runs.isEmpty)
        let url = root.appendingPathComponent("recovered.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: url)
        let copy = try await ProjectStore.open(at: url)
        var ledger = try await copy.quickCreationState()
        #expect(ledger.runs.first == selected)
        ledger.drafts[0].node.parameters["task"] = .text("edit")
        try await copy.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        try await copy.close()
        #expect(await engine.requests.count == 1)
        try await canvas.close(); try await store.close()
    }

    @Test func onlyFirstBatchItemFitsAndRetryPreservesItsOutput() async throws {
        let (store, engine, seed, canvas) = try await fixture()
        seed.setAttempts(3, draftID: try #require(seed.draft?.id))
        try await seed.flush()
        let draft = try #require(seed.draft)
        var ledger = seed.state
        ledger.runs = (0..<(ProjectStorageBudget.quickRuns - 1)).map { index in
            QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: index == 0 ? .failed : .completed,
                           outputs: [:], candidates: [], issue: index == 0 ? "QA" : nil)
        }
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        let quick = QuickGenerationController(store: store) { canvas.services }
        await quick.load()
        quick.start(); await quick.waitForCompletion()
        #expect(quick.errorCode == "project.failure.quickRecordSizeLimit")
        #expect(quick.state.runs == ledger.runs)
        #expect(await engine.requests.isEmpty)
        quick.setAttempts(1, draftID: draft.id)
        quick.start(); await quick.waitForCompletion()
        try #require(quick.state.runs.count == ProjectStorageBudget.quickRuns)
        let kept = try #require(quick.state.runs.last)
        #expect(kept.status == .completed && kept.attemptIndex == 1 && !kept.outputs.isEmpty)
        #expect(quick.errorCode == nil)
        #expect(quick.saveIssue == nil)
        let failed = try #require(quick.state.runs.first)
        try #require(quick.canRetry(failed))
        #expect(quick.retryUnavailableReason(failed) == nil)
        quick.retryAttempt(failed.id); await quick.waitForCompletion()
        #expect(quick.errorCode == "project.failure.quickRecordSizeLimit")
        #expect(quick.state.runs.first == failed && quick.state.runs.last == kept)
        #expect(await engine.requests.count == 1)
        try await quick.prepareForTermination()
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.quickCreationState()
        #expect(saved.runs.count == ProjectStorageBudget.quickRuns && saved.runs.first == failed && saved.runs.last == kept)
        try await reopened.close()
    }

    @Test func publishedQuickRetryIsNotInheritedByLoadedControllers() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let other = QuickGenerationController(store: store) { throw DIssue("No execution") }
        await other.load()
        let before = quick.state
        var attempted = before
        attempted.drafts[0].node.parameters["task"] = .text("own pending publication")
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: before.revision,
                afterPublication: { throw DIssue("controlled publication failure") })
        }
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let published = try Data(contentsOf: file)
        _ = try await store.quickCreationState(); _ = try await store.backupPlan()
        await #expect(throws: ProjectStoreError.externalModification) {
            try await other.flush()
        }
        await #expect(throws: ProjectStoreError.externalModification) {
            try await quick.flush()
        }
        #expect(try Data(contentsOf: file) == published)
        let saved = try await store.saveQuickCreationState(attempted, expectedRevision: before.revision)
        #expect(saved == before.revision + 1)
        try await canvas.close(); try await store.close()
    }

    @Test func independentQuickTokensKeepPublishedRetryOwnershipAndExactBytes() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let publisher = try await store.loadQuickCreationStateForWriting()
        let other = try await store.loadQuickCreationStateForWriting()
        #expect(publisher.state == other.state)
        let baseRevision = publisher.state.revision
        var attempted = publisher.state
        attempted.drafts[0].node.parameters["task"] = .text("token-owned publication")
        var competing = other.state
        competing.drafts[0].node.parameters["task"] = .text("other token must not overwrite")
        let injected = DIssue("controlled token publication failure")
        await #expect(throws: injected) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: baseRevision,
                token: publisher.token, afterPublication: { throw injected })
        }
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let published = try Data(contentsOf: file)
        var expectedPublication = attempted; expectedPublication.revision = baseRevision + 1
        #expect(try JSONDecoder().decode(QuickCreationState.self, from: published) == expectedPublication)
        for inspect in [false, true] {
            if inspect {
                #expect(try await store.quickCreationState() == expectedPublication)
                let plan = try await store.backupPlan()
                #expect(plan.files.first { $0.relativePath == "quick-creation.json" }?.data == published)
            }
            await #expect(throws: ProjectStoreError.externalModification) {
                _ = try await store.saveQuickCreationState(competing, expectedRevision: other.state.revision,
                    token: other.token)
            }
            #expect(try Data(contentsOf: file) == published)
        }
        // Reading the new revision after a failed sync does not transfer the receipt.
        let later = QuickGenerationController(store: store) { throw DIssue("No execution") }
        await later.load()
        try #require(later.isLoaded && later.state == expectedPublication)
        await #expect(throws: ProjectStoreError.externalModification) {
            try await later.prepareForTermination()
        }
        #expect(try Data(contentsOf: file) == published)
        // Only the original token can recover its exact post-publication failure.
        let advanced = try await store.saveQuickCreationState(attempted, expectedRevision: baseRevision,
            token: publisher.token)
        #expect(advanced.revision == baseRevision + 1)
        var expectedRetry = attempted; expectedRetry.revision = advanced.revision
        let retried = try Data(contentsOf: file)
        #expect(retried == published)
        #expect(try JSONDecoder().decode(QuickCreationState.self, from: retried) == expectedRetry)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(competing, expectedRevision: other.state.revision,
                token: other.token)
        }
        #expect(try Data(contentsOf: file) == retried)
        // Exercise exact-byte protection while this same token owns another pending
        // publication. A legal change at its published revision must revoke the exception.
        attempted.drafts[0].node.parameters["task"] = .text("second token-owned publication")
        await #expect(throws: injected) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: advanced.revision,
                token: advanced, afterPublication: { throw injected })
        }
        let secondPublication = try Data(contentsOf: file)
        var external = try JSONDecoder().decode(QuickCreationState.self, from: secondPublication)
        #expect(external.revision == advanced.revision + 1)
        #expect(external.drafts[0].node.parameters["task"] == .text("second token-owned publication"))
        external.drafts[0].node.parameters["task"] = .text("external change at same published revision")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let externalBytes = try encoder.encode(external)
        #expect(externalBytes != secondPublication)
        try externalBytes.write(to: file)
        #expect(try await store.quickCreationState() == external)
        let plan = try await store.backupPlan()
        #expect(plan.files.first { $0.relativePath == "quick-creation.json" }?.data == externalBytes)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: advanced.revision, token: advanced)
        }
        #expect(try Data(contentsOf: file) == externalBytes)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(competing, expectedRevision: other.state.revision,
                token: other.token)
        }
        #expect(try Data(contentsOf: file) == externalBytes)
        try await canvas.close(); try await store.close()
    }

    @Test func firstLegacyPublicationFailureKeepsItsBaselineThroughReadonlyInspection() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("QuickPending-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: folder.appendingPathComponent("pending.dproject"), name: "pending")
        var state = QuickCreationState(); state.textPresentation = .single
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(state, expectedRevision: 0,
                afterPublication: { throw DIssue("first publication failure") })
        }
        #expect(try await store.quickCreationState().revision == 1)
        _ = try await store.backupPlan()
        #expect(try await store.saveQuickCreationState(state, expectedRevision: 0) == 1)
        let current = try await store.quickCreationState()
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(current, expectedRevision: current.revision,
                afterPublication: { throw DIssue("another publication failure") })
        }
        var external = try await store.quickCreationState(); external.textPresentation = .chat
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(external)
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        try bytes.write(to: file)
        _ = try await store.quickCreationState(); _ = try await store.backupPlan()
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(current, expectedRevision: current.revision)
        }
        #expect(try Data(contentsOf: file) == bytes)
        try await store.close()
    }

    @Test func publishedQuickStateFailureCanRetryWithoutAcceptingOtherWriters() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let before = quick.state
        var attempted = before; attempted.revision += 1
        attempted.drafts[0].node.parameters["task"] = .text("own publication")
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: before.revision,
                afterPublication: { throw DIssue("controlled failure after atomic publication") })
        }
        let revised = try await store.saveQuickCreationState(attempted, expectedRevision: before.revision)
        #expect(revised == before.revision + 1)
        let saved = try await store.quickCreationState()
        #expect(saved.drafts[0].node.parameters["task"] == .text("own publication"))
        // The original controller is deliberately stale; it must not overwrite this externally advanced version.
        await #expect(throws: (any Error).self) { try await quick.flush() }
        try await canvas.close(); try await store.close()
    }

    @Test func recoveryGroupsInterleavedPublicationsByRunAndAttemptInArchiveOrder() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        try await quick.flush()
        let draft = try #require(quick.draft)
        let failed = UUID(), interrupted = UUID(), completed = UUID(), attempt = WorkflowCandidate(seed: "7")
        var ledger = quick.state
        ledger.runs = [
            .init(id: failed, draft: draft, createdAt: Date(), status: .failed, outputs: [:], candidates: [attempt], issue: nil),
            .init(id: completed, draft: draft, createdAt: Date(), status: .completed, outputs: [:], candidates: [], issue: nil),
            .init(id: interrupted, draft: draft, createdAt: Date(), status: .interrupted, outputs: [:], candidates: [], issue: nil)
        ]
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        func publish(_ name: String, _ stepID: UUID) async throws -> WorkflowAssetReference {
            let asset = try await store.publishWorkflowAsset(data: Data(name.utf8), mediaType: "text/plain",
                name: name, operationID: draft.node.operationID, stepID: stepID)
            return asset.record.reference
        }
        let first = try await publish("first", failed)
        let other = try await publish("other", interrupted)
        let candidate = try await publish("attempt", attempt.attemptID)
        _ = try await publish("skip", completed)
        let last = try await publish("last", failed)
        let grouped = try await store.workflowAssets(forStepIDs: [interrupted, failed, attempt.attemptID])
        #expect(grouped == [failed: [first, last], interrupted: [other], attempt.attemptID: [candidate]])

        let restored = QuickGenerationController(store: store) { throw DIssue("unexpected inference") }
        await restored.load()
        #expect(restored.isLoaded && restored.error == nil)
        let runs = try await store.quickCreationState().runs
        try #require(runs.map(\.id) == [failed, completed, interrupted])
        #expect(Set(runs[0].outputs.values.compactMap(\.asset)) == Set([first, last, candidate]))
        #expect(runs[1].outputs.isEmpty)
        #expect(runs[2].outputs.values.compactMap(\.asset) == [other])
        #expect(await engine.requests.isEmpty)
        try await canvas.close(); try await store.close()
    }

    @Test(arguments: ["corrupt", "future", "nothingToRecover"])
    func recoveryRequiresVerifiedEditableWorkflowOnlyForPendingRecords(scenario: String) async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let draft = try #require(quick.draft)
        let id = UUID(), skip = scenario == "nothingToRecover"
        var ledger = quick.state
        ledger.runs = [.init(id: id, draft: draft, createdAt: Date(), status: skip ? .partial : .running,
            outputs: [:], candidates: [WorkflowCandidate(seed: "42")], issue: nil)]
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        _ = try await store.publishWorkflowAsset(data: Data("kept".utf8), mediaType: "text/plain",
            name: "kept", operationID: draft.node.operationID, stepID: id)
        try await canvas.close()
        var manifest = await store.snapshot()
        let pointer = try #require(manifest.workflowSnapshot)
        let workflow = store.rootURL.appendingPathComponent(pointer.relativePath)
        let sidecar = store.rootURL.appendingPathComponent("quick-creation.json")
        let before = try Data(contentsOf: sidecar)
        try await store.close()
        let future = scenario == "future"
        var bytes = try Data(contentsOf: workflow)
        if future {
            bytes = Data(#"{"version":999,"extra":"keep"}"#.utf8)
            try bytes.write(to: workflow)
            manifest.workflowSnapshot = .init(generation: pointer.generation, byteCount: bytes.count,
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            try JSONEncoder().encode(manifest).write(to: store.rootURL.appendingPathComponent(ProjectStore.manifestFilename))
        }
        let reopened = try await ProjectStore.open(at: store.rootURL)
        if !future {
            // Warm the validated archive, then change its bytes without changing the length.
            let prior = try await reopened.workflowAssets(forStepID: id)
            try #require(prior.count == 1)
            bytes[0] ^= 1
            try bytes.write(to: workflow)
        }
        let restored = QuickGenerationController(store: reopened) { throw DIssue("unexpected inference") }
        await restored.load()
        let code = future ? "workflow.readOnly.version" : "project.failure.workflowSnapshotDigestMismatch"
        #expect(restored.isLoaded == skip)
        #expect(restored.errorCode == (skip ? nil : code))
        let metadata = try await reopened.libraryMetadataSnapshots()
        let item = try #require(metadata.first)
        #expect(item.record == nil && item.sourceIssueCode == code)
        try await reopened.close()
        #expect(try Data(contentsOf: sidecar) == before)
        #expect(try Data(contentsOf: workflow) == bytes)
    }

    @Test(arguments: [false, true]) func sharedRuntimeResultCopyRejectsWrongOwnerAndChangedFiles(declared: Bool) async throws {
        try await withFixture { fixture in
            let owner = try await ProjectStore.create(at: fixture.project, name: "runtime owner")
            let destination = try await ProjectStore.create(at: fixture.directory.appendingPathComponent("destination.dproject"), name: "project")
            let request: InferenceRequest
            if declared {
                let spec = try #require(DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" })
                let image = ImageRequest(prompt: "Test", width: 512, height: 512, steps: 4, guidanceScale: 1, seed: .max)
                let call = try spec.imageInvocation(image, resolved: ImageExecutionCapability.verified512.profile,
                                                    directory: owner.artifactDirectory)
                request = try .freeze(model: .init(directory: fixture.directory, revision: spec.executionRevision, installationID: UUID()),
                                      input: .declared(call))
            } else { request = fixture.request() }
            _ = try await destination.enqueue(request: request, artifactOwner: owner)
            let output = try fixture.publishPNG(jobID: request.id, size: declared ? 512 : 8)
            let bytes = try Data(contentsOf: output)
            let result = InferenceResult(artifacts: [.init(url: output, mediaType: "image/png")])
            let copied = try await destination.copyRuntimeResult(result, request: request, from: owner)
            #expect(try Data(contentsOf: #require(copied.artifacts.first?.url)) == bytes)
            let retried = try await destination.copyRuntimeResult(result, request: request, from: owner)
            #expect(retried.artifacts == copied.artifacts)
            await #expect(throws: (any Error).self) { try await destination.copyRuntimeResult(result, request: fixture.request(), from: owner) }
            let copiedURL = try #require(copied.artifacts.first?.url)
            try Data("controlled changed destination".utf8).write(to: copiedURL)
            await #expect(throws: (any Error).self) { try await destination.copyRuntimeResult(result, request: request, from: owner) }
            #expect(try Data(contentsOf: output) == bytes)
            #expect(try Data(contentsOf: copiedURL) == Data("controlled changed destination".utf8))
            try await destination.close(); try await owner.close()
        }
    }
}
