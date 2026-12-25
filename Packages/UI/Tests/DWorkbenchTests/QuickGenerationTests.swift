import DInference
import CryptoKit
import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

#if DEBUG
// The tests-only pass on the old Store still compiles. Without the checkpoint
// the cancellation and interrupted-copy cases will incorrectly report success.
private protocol CollectionCheckpointFallback {}
extension ProjectStore: CollectionCheckpointFallback {}
private extension CollectionCheckpointFallback {
    static var collectionFault: TaskLocal<(@Sendable (Bool, WorkflowStoreCheckpoint) throws -> Void)?> {
        TaskLocal(wrappedValue: nil)
    }
}
#endif

private actor QuickFixtureEngine: InferenceEngine {
    private(set) var requests: [InferenceRequest] = []
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        requests.append(request)
        return .init(id: request.id, events: AsyncThrowingStream { c in
            c.yield(.textDelta("测试结果 👩🏽‍🎨 e\u{301}")); c.finish()
        }, cancel: {}, outcome: { .completed(.init(metadata: ["fixture": "CPU"])) })
    }
}

@Suite("Quick generation ownership", .serialized) @MainActor
struct QuickGenerationTests {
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
        let reopened = QuickGenerationController(store: store) { throw WorkflowIssue("No inference") }
        await reopened.load()
        #expect(reopened.draft == quick.draft && reopened.state.drafts.contains(prior))
        #expect(reopened.state.runs.isEmpty)
    }
    @Test func transferredVideoKeepsRationalFrameRateExactMiBAndInvalidInputs() throws {
        let source = VideoCreationDraft(prompt: "Boat", fpsNumeratorText: "30000", fpsDenominatorText: "1001", memoryBudgetMiBText: "1537")
        var copy = try QuickProjectDraftTransfer.video(source, modelID: "video:fixture", title: "Saved document")
        #expect(QuickGenerationController.validationIssue(copy) == nil)
        #expect(try WorkflowVideoDraftParameters.frameRate(copy.node.parameters) == .init(numerator: 30000, denominator: 1001))
        #expect(try WorkflowVideoDraftParameters.memoryBudgetBytes(copy.node.parameters) == 1537 * 1_048_576)
        #expect(copy.node.parameters["memoryBudgetGiB"] == nil)
        copy.node.parameters["memoryBudgetMiBText"] = .text("0")
        #expect(QuickGenerationController.validationIssue(copy) != nil)
        copy.node.parameters["memoryBudgetMiBText"] = .text("")
        #expect(try WorkflowVideoDraftParameters.memoryBudgetBytes(copy.node.parameters) == nil)
        copy.node.parameters["memoryBudgetGiB"] = .integer(12)
        #expect(QuickGenerationController.validationIssue(copy) != nil)
        copy.node.parameters["memoryBudgetMiBText"] = nil
        copy.node.parameters["frameRateDenominator"] = nil
        copy.fieldText = [:]
        #expect(try WorkflowVideoDraftParameters.frameRate(copy.node.parameters) == .init(numerator: 30000))
        #expect(try WorkflowVideoDraftParameters.memoryBudgetBytes(copy.node.parameters) == 12 * 1_073_741_824)
    }
    @Test func projectRandomIsCapturedOnceWithoutChangingEditableDraft() throws {
        var source = try QuickProjectDraftTransfer.image(.init(prompt: "Boat", randomSeed: true, seedText: "unfinished"),
            capability: .verified512, modelID: "image:fixture", title: "Saved document", reference: nil)
        source.attempts = 3
        var calls = 0
        let captured = try QuickGenerationController.captureNewAttempts(source, nextSeed: { calls += 1; return UInt64.max })
        #expect(calls == 1)
        #expect(captured.map { $0.node.parameters["seed"]?.string } == [String(UInt64.max), "0", "1"])
        #expect(captured.allSatisfy { $0.node.parameters["randomSeed"] == .flag(false) })
        #expect(source.node.parameters["randomSeed"] == .flag(true) && source.node.parameters["seed"] == .text("unfinished"))
        let roundTrip = try JSONDecoder().decode(QuickDraft.self, from: JSONEncoder().encode(captured[0]))
        #expect(roundTrip == captured[0])
        let next = try QuickGenerationController.captureNewAttempts(source, nextSeed: { calls += 1; return 17 })
        #expect(calls == 2 && next[0].node.parameters["seed"] == .text("17"))
    }
    @Test func transferredImageUsesOriginalReferenceRecipeAndKeepsUnknownProfileBlocked() throws {
        let saved = ProjectDraft(prompt: "Boat", randomSeed: false, seedText: "42")
        let reference = WorkflowAssetReference(projectID: UUID(), assetID: UUID(), kind: .image,
            sha256: String(repeating: "a", count: 64))
        let input = ImageReference(url: URL(fileURLWithPath: "/fixture/reference.rgb"), sha256: reference.sha256,
            byteCount: 512 * 512 * 3, width: 512, height: 512)
        let draft = try QuickProjectDraftTransfer.image(saved, capability: .scalableKlein4B,
            modelID: "image:fixture", title: "Original", reference: reference)
        try WorkflowRegistry.standard.validate(draft.node)
        #expect(draft.inputs["ref"] == .asset(reference))
        let request = try WorkflowImageRecipe.klein(capability: .scalableKlein4B)
            .request(node: draft.node, prompt: saved.prompt, seed: 42, reference: input)
        #expect(request.executionProfile == ImageExecutionCapability.referenceKlein4B.profile)
        #expect(try request.resolvedReferences() == [input])
        let plain = try QuickProjectDraftTransfer.image(saved, capability: .scalableKlein4B,
            modelID: "image:fixture", title: "Original", reference: nil)
        let plainRequest = try WorkflowImageRecipe.klein(capability: .scalableKlein4B)
            .request(node: plain.node, prompt: saved.prompt, seed: 42, reference: nil)
        #expect(plainRequest.executionProfile == saved.imageSettings.executionProfile)
        let added = try WorkflowImageRecipe.klein(capability: .scalableKlein4B)
            .request(node: plain.node, prompt: saved.prompt, seed: 42, reference: input)
        #expect(added.executionProfile == ImageExecutionCapability.referenceKlein4B.profile)
        let removed = try WorkflowImageRecipe.klein(capability: .scalableKlein4B)
            .request(node: draft.node, prompt: saved.prompt, seed: 42, reference: nil)
        #expect(removed.executionProfile == saved.imageSettings.executionProfile)
        var unknown = saved
        unknown.imageSettings = .init(executionProfile: .init(identifier: "unknown", revision: 71))
        #expect(throws: WorkflowIssue.self) {
            try QuickProjectDraftTransfer.image(unknown, capability: .scalableKlein4B,
                modelID: "image:fixture", title: "Original", reference: nil)
        }
        #expect(saved.imageSettings.executionProfile == ImageExecutionCapability.verified512.profile)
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
        for key in WorkflowQwenSampling.keys {
            legacy.drafts[index].node.parameters[key] = oldValues[key]
            legacy.drafts[index].fieldText[key] = oldText[key]
        }
        legacy.drafts[index].fieldText["maximumOutputTokens"] = "256"
        try await store.saveQuickCreationState(legacy, expectedRevision: legacy.revision)
        let editor = QuickGenerationController(store: store) { throw WorkflowIssue("No inference") }
        await editor.load()
        let original = try #require(editor.draft)
        let recommended = try #require(WorkflowQwenSampling.recommended(operationID: original.node.operationID, thinking: true))
        #expect(editor.replaceSampling(recommended, fieldText: [:], draftID: original.id, nodeID: original.node.id))
        try await editor.flush()
        let applied = try #require(editor.draft)
        #expect(applied.node.parameters.filter { WorkflowQwenSampling.keys.contains($0.key) } == recommended)
        #expect(applied.fieldText["maximumOutputTokens"] == "256")

        #expect(editor.replaceSampling(oldValues, fieldText: oldText, draftID: original.id, nodeID: original.node.id))
        try await editor.flush()
        let reopened = QuickGenerationController(store: store) { throw WorkflowIssue("No inference") }
        await reopened.load()
        #expect(reopened.draft == original)
        #expect(reopened.state.runs == legacy.runs)
    }

    @Test func newDraftUsesCreationLanguageButExistingDraftKeepsItsTitle() async throws {
        let (_, _, quick, _) = try await fixture()
        quick.creationText = { _, _ in "New model draft" }
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "first")
        let first = try #require(quick.draft)
        #expect(first.node.title == "New model draft")
        quick.creationText = { _, _ in "新模型草稿" }
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "second")
        #expect(quick.draft?.node.title == "新模型草稿")
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "first")
        #expect(quick.draft?.node == first.node)
    }
    @Test func inputActivityBlocksCloseAndLateCommitAfterOwnerStopsAdmitting() async throws {
        let (store, _, _, canvas) = try await fixture()
        var allowed = true
        let quick = QuickGenerationController(store: store, allowsSubmission: { allowed }) { throw WorkflowIssue("Never generate") }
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
        let quick = QuickGenerationController(store: store, allowsSubmission: { admitsNew }) { throw WorkflowIssue("Never generate") }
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

    @Test func rejectedNodeCannotForwardPreviousDraftToChat() async throws {
        let (store, _, quick, canvas) = try await fixture()
        let before = quick.state
        let vlm = try #require(try TextModelProfiles.registeredVLM().first)
        let id = "text:" + vlm.revision
        var node = try #require(WorkflowRegistry.standard.operation("d.text.rewrite")?.definition.makeNode())
        node.parameters["modelID"] = .text(id)
        #expect(!quick.useSettings(node))
        #expect(quick.state == before)
        canvas.addNode(operationID: "d.text.rewrite")
        let target = try #require(canvas.modelSelectionTarget())
        canvas.bindModel(id, to: target)
        #expect(canvas.isCurrent(target))
        try await quick.flush()
        try await store.close()
    }

    @Test func r5QuickCompetingWriteAfterPreflight() async throws {
        let (store, _, _, _) = try await fixture()
        let first = try await store.loadQuickCreationStateForWriting()
        _ = try await store.saveQuickCreationState(first.state, expectedRevision: first.state.revision, token: first.token)
        let loaded = try await store.loadQuickCreationStateForWriting()
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let other = try Data(contentsOf: file) + Data([32])
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(loaded.state, expectedRevision: loaded.state.revision,
                token: loaded.token, beforeWrite: { try other.write(to: file, options: .atomic) })
        }
        #expect(try Data(contentsOf: file) == other)
        try await store.close(preserveExternalChanges: true)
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
        let restored = QuickGenerationController(store: reopened) { throw WorkflowIssue("No inference") }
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

    @Test func r5MissingModelUsesOnlyUniqueDestinationInstallation() async throws {
        let identity = "image:" + (try ModelCatalog.flux2()).revision
        let operation = "d.image.generate"
        let file = ModelID()
        let (store, engine, quick, canvas) = try await fixture(quickSelection: { route, manual in
            #expect(route == operation)
            return .resolve(manual: manual, project: nil, quick: nil, compatible: [identity],
                            installations: [identity: [file]], selected: [:], unavailable: [])
        })
        let a = try #require(quick.draft)
        var node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
        node.parameters["modelID"] = nil
        node.parameters["promptText"] = .text("B")
        #expect(quick.useSettings(node))
        #expect(node.parameters["modelID"] == nil)
        #expect(quick.draft?.node.parameters["modelID"] == .text(identity))
        #expect(quick.draft?.node.id != node.id && quick.canStart)
        #expect(quick.state.drafts.contains(a) && quick.state.runs.isEmpty)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func r5AmbiguousCanvasChoiceRejectsCancelledBinding() async throws {
        let identity = "image:" + (try ModelCatalog.flux2()).revision
        let files = [ModelID(), ModelID()]
        let (store, engine, quick, canvas) = try await fixture(quickSelection: { _, manual in
            .resolve(manual: manual, project: nil, quick: nil, compatible: [identity],
                     installations: [identity: files], selected: [:], unavailable: [])
        })
        var node = try #require(WorkflowRegistry.standard.operation("d.image.generate")?.definition.makeNode())
        node.parameters["modelID"] = nil
        node.parameters["promptText"] = .text("B")
        try #require(quick.useSettings(node))
        let pending = quick.state
        #expect(!quick.canStart)
        let cancelled = Task { @MainActor in
            quick.select(operationID: node.operationID, modelID: identity)
        }
        cancelled.cancel()
        #expect(await cancelled.value == false)
        #expect(quick.state == pending)
        #expect(quick.select(operationID: node.operationID, modelID: identity))
        #expect(quick.draft?.id == pending.selectedDraftID && quick.canStart)
        #expect(quick.state.runs.isEmpty)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func r5MultipleTextModelsKeepSingleDraftAndInputsUntilChoice() async throws {
        let operation = WorkflowModelRoutes.qwen35
        let identities = try TextModelProfiles.registeredVLM().filter { $0.operationID == operation }
            .map { "text:" + $0.revision }
        let files = Dictionary(uniqueKeysWithValues: identities.map { ($0, [ModelID()]) })
        try #require(files.count > 1)
        let chosen = try #require(identities.first { WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: $0) })
        let (store, engine, quick, canvas) = try await fixture(quickSelection: { _, manual in
            .resolve(manual: manual, project: nil, quick: nil, compatible: Set(identities),
                     installations: files, selected: [:], unavailable: [])
        })
        let a = try #require(quick.draft)
        let chat = try await store.chatState()
        var node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
        node.parameters["modelID"] = .text("")
        node.parameters["task"] = .text("B")
        let inputs: [String: WorkflowValue] = ["content": .data(.text("keep"))]
        try #require(quick.useSettings(node, inputs: inputs))
        let pending = try #require(quick.draft)
        #expect(!quick.canStart && quick.textPresentation == .single)
        quick.setFieldText("maximumOutputTokens", text: "1-", draftID: pending.id)
        var expected = try #require(quick.draft)
        expected.node.parameters["modelID"] = .text(chosen)
        #expect(quick.select(operationID: operation, modelID: chosen))
        #expect(quick.draft == expected && quick.draft?.inputs == inputs)
        #expect(!quick.canStart && quick.state.drafts.contains(a))
        #expect(quick.state.runs.isEmpty)
        #expect(try await store.chatState() == chat)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    private func fixture(quickSelection: (@MainActor (String, String?) -> WorkflowModelResolution)? = nil)
        async throws -> (ProjectStore, QuickFixtureEngine, QuickGenerationController, WorkflowController) {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("Quick-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: folder.appendingPathComponent("自动创作.dproject"), name: "CPU fixture")
        let engine = QuickFixtureEngine()
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        func services() -> WorkflowServices { WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: folder, revision: identity), backendID: "fixture.text")
        } }
        let quick = QuickGenerationController(store: store) {
            guard let quickSelection else { return services() }
            return WorkflowServices(store: store, session: session, operationSelection: quickSelection) { _, _ in
                throw WorkflowIssue("No inference")
            }
        }
        let canvas = WorkflowController(services: services()); await canvas.load()
        await quick.load(); quick.select(operationID: "d.model.language", modelID: "text:A")
        let id = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text("重写这段话"), draftID: id)
        return (store, engine, quick, canvas)
    }

    private func imageData() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(.init(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(context.makeImage()), data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func r52ExportResultSurvivesReopenAndLateCollision() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.selectCategory(.image)
        let model = "image:" + (try ModelCatalog.flux2()).revision
        try #require(quick.select(operationID: "d.image.generate", modelID: model))
        let id = try #require(quick.draft?.id)
        quick.setParameter("promptText", value: .text("小王子海报"), draftID: id)
        try await quick.flush()
        var state = quick.state
        let runID = UUID(), draft = try #require(quick.draft)
        let asset = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "R52-ExportFixture", operationID: draft.node.operationID, stepID: runID)
        let ref = asset.record.reference
        state.runs.append(.init(id: runID, draft: draft, createdAt: Date(), status: .completed,
            outputs: ["image": .asset(ref)], candidates: [], issue: nil))
        _ = try await store.saveQuickCreationState(state, expectedRevision: state.revision)
        try await canvas.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let result = QuickGenerationController(store: reopened) { throw WorkflowIssue("No inference") }
        await result.load()
        try #require(result.state.runs.last?.outputs["image"] == .asset(ref))
        let token = try await reopened.readOnlyAsset(id: ref.assetID, reference: ref).token
        let target = reopened.rootURL.deletingLastPathComponent().appendingPathComponent("小王子海报 (3).png")
        let collided = Data([1, 2, 3])
        try collided.write(to: target, options: .withoutOverwriting)
        let before = try target.resourceValues(forKeys: [.contentModificationDateKey])
        do {
            try await reopened.exportReadOnlyCopy(token, to: target)
            Issue.record("Overwrote a competing file")
        } catch {
            #expect(WorkflowIssue.presentation(for: error)?.code == "project.failure.alreadyExists")
        }
        #expect(try Data(contentsOf: target) == collided)
        #expect(try target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == before.contentModificationDate)
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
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
        let restored = QuickGenerationController(store: reopened) { throw WorkflowIssue("must not execute") }
        await restored.load()
        #expect(restored.state == saved)
        #expect(restored.draft?.node.parameters["loadingStrategy"] == .text("ssdLayered"))
        #expect(try restored.inputAssetItems(port: port, draftID: draft.id) == [firstItems[1]])
        try restored.removeInputAsset(firstItems[1].id, port: port, draftID: draft.id)
        #expect(restored.draft?.inputs[port.id] == nil)
        #expect(await engine.requests.isEmpty)
        try await restored.flush(); try await reopened.close()
    }

    @Test func importedAssetBatchRejectsWrongKindAndStaleCallbacksWithoutChangingDraft() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let operation = try #require(WorkflowRegistry.standard.definitions.first {
            $0.modelKind != nil && $0.inputs.contains(where: { $0.assetListKind == .image })
        })
        quick.select(operationID: operation.id, modelID: "fixture:ordered")
        let captured = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first(where: { $0.assetListKind == .image }))
        let image = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png", metadata: .init(width: 2, height: 2), name: "retained image",
            operationID: "d.asset.import").record.reference
        let text = try await store.publishWorkflowAsset(data: Data("wrong kind".utf8), mediaType: "text/plain", name: "retained text",
            operationID: "d.asset.import").record.reference
        #expect(throws: WorkflowIssue.self) {
            try quick.commitImportedAssets([image, text], port: port, draftID: captured.id,
                                           expectedNode: captured.node, expectedInputs: captured.inputs)
        }
        #expect(quick.draft?.inputs[port.id] == nil)
        quick.setInput(port.id, value: .asset(image), draftID: captured.id)
        #expect(throws: WorkflowIssue.self) {
            try quick.commitImportedAssets([image], port: port, draftID: captured.id,
                                           expectedNode: captured.node, expectedInputs: captured.inputs)
        }
        #expect(quick.draft?.inputs[port.id] == .asset(image))
        quick.select(operationID: "d.model.language", modelID: "text:other")
        let other = quick.draft
        #expect(throws: WorkflowIssue.self) {
            try quick.commitImportedAssets([image], port: port, draftID: captured.id,
                                           expectedNode: captured.node, expectedInputs: [port.id: .asset(image)])
        }
        #expect(quick.draft == other)
        #expect(await store.snapshot().assets.contains(where: { $0.id == image.assetID }))
        #expect(await store.snapshot().assets.contains(where: { $0.id == text.assetID }))
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func invalidOrderedInputIsVisibleAndOnlyExplicitSnapshotClearAllowsImport() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        quick.setParameter("promptText", value: .text("Controlled input test"), draftID: try #require(quick.draft?.id))
        let draftID = try #require(quick.draft?.id)
        let port = try #require(quick.definition?.inputs.first(where: { $0.assetListKind == .image }))
        let image = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "retained image", operationID: "d.asset.import").record.reference
        let invalid: [(WorkflowValue, String)] = [
            (.data(.list(element: .asset(.image), items: [])), "列表为空"),
            (.data(.text("wrong type")), "不是有序资产列表"),
            (.data(.list(element: .asset(.image), items: [
                .init(id: "duplicate", value: .asset(image)), .init(id: "duplicate", value: .asset(image))])), "重复项目身份")
        ]
        for (value, reason) in invalid {
            quick.setInput(port.id, value: value, draftID: draftID)
            let captured = try #require(quick.draft)
            #expect(quick.inputIssue?.contains(reason) == true && !quick.canStart)
            #expect(throws: WorkflowIssue.self) { try quick.inputAssetItems(port: port, draftID: draftID) }
            #expect(throws: WorkflowIssue.self) {
                try quick.commitImportedAssets([image], port: port, draftID: draftID,
                                               expectedNode: captured.node, expectedInputs: captured.inputs)
            }
            #expect(quick.draft?.inputs[port.id] == value)
            quick.start()
            #expect(await engine.requests.isEmpty)
            try quick.clearInputAssetList(port: port, draftID: draftID,
                                          expectedNode: captured.node, expectedInputs: captured.inputs)
            #expect(quick.draft?.inputs[port.id] == nil)
            #expect(quick.inputIssue == nil)
            #expect(quick.canStart)
            try quick.commitImportedAssets([image], port: port, draftID: draftID,
                                           expectedNode: captured.node, expectedInputs: [:])
            #expect(try port.resolveAssets(#require(quick.draft?.inputs[port.id])) == [image])
        }
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func clearOrderedInputRejectsChangedDraftNodeAndInputSnapshot() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:vlm")
        let captured = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first(where: { $0.assetListKind == .image }))
        quick.setInput(port.id, value: .data(.list(element: .asset(.image), items: [])), draftID: captured.id)
        let invalid = try #require(quick.draft)
        quick.setParameter("task", value: .text("changed"), draftID: captured.id)
        #expect(throws: WorkflowIssue.self) {
            try quick.clearInputAssetList(port: port, draftID: captured.id,
                                          expectedNode: invalid.node, expectedInputs: invalid.inputs)
        }
        #expect(quick.draft?.inputs[port.id] == invalid.inputs[port.id])
        let changedNode = try #require(quick.draft)
        quick.setInput("content", value: .data(.text("changed content")), draftID: captured.id)
        #expect(throws: WorkflowIssue.self) {
            try quick.clearInputAssetList(port: port, draftID: captured.id,
                                          expectedNode: changedNode.node, expectedInputs: changedNode.inputs)
        }
        quick.select(operationID: "d.model.language", modelID: "text:other")
        #expect(throws: WorkflowIssue.self) {
            try quick.clearInputAssetList(port: port, draftID: captured.id,
                                          expectedNode: invalid.node, expectedInputs: invalid.inputs)
        }
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func canvasLanguageSettingsOpenSingleDraftWithoutOverwritingChat() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: "d.model.language", modelID: "text:fixture")
        quick.selectTextPresentation(.chat)
        var node = try #require(quick.draft?.node)
        node.parameters["task"] = .text("from canvas")
        let chatBefore = try await store.chatState()
        #expect(quick.useSettings(node))
        #expect(quick.textPresentation == .single)
        try await quick.flush()
        #expect(try await store.chatState() == chatBefore)
        #expect(await engine.requests.isEmpty)
        try await canvas.close(); try await store.close()
    }

    @Test func canvasSettingsPreserveUnsavedImageDraftAfterReopen() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        let id = try #require(quick.draft?.id)
        let asset = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "ref", operationID: "d.asset.import").record.reference
        quick.setParameter("promptText", value: .text("A"), draftID: id)
        quick.setInput("ref", value: .asset(asset), draftID: id)
        let original = try #require(quick.draft)
        var node = original.node
        node.parameters["promptText"] = .text("B")
        #expect(quick.useSettings(node))
        #expect(quick.draft?.id != original.id)
        #expect(quick.draft?.inputs.isEmpty == true)
        #expect(quick.state.drafts.contains(original))
        try await quick.flush(); try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.quickCreationState()
        #expect(saved.drafts.contains(original))
        #expect(saved.drafts.first { $0.id == saved.selectedDraftID }?.node.parameters["promptText"] == .text("B"))
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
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

    @Test func fixedToolDropCreatesOneUndoableGraphAndRejectsUnknownVersion() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        var input = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("tool value"))
        var body = WorkflowGraph(nodes: [input])
        body.interface = .init(outputs: [.init(name: "output", nodeID: input.id, schema: .text)])
        let tool = WorkflowToolDefinition(name: "fixed", graph: body)
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [], runs: [], expectedRevision: archive.revision, tools: [tool])
        await canvas.load()
        #expect(canvas.graph == nil)
        canvas.addTool(.init(name: "unknown", graph: body))
        #expect(canvas.graph == nil && canvas.selectedNodeID == nil)
        canvas.addTool(tool, x: -120, y: 340)
        #expect(canvas.graph?.nodes.count == 1)
        let node = try #require(canvas.graph?.nodes.first)
        #expect(canvas.selectedNodeID == node.id)
        #expect(canvas.graph?.layout.first?.x == -120)
        #expect(canvas.graph?.layout.first?.y == 340)
        #expect(await engine.requests.isEmpty)
        canvas.undo()
        #expect(canvas.graphs.isEmpty)
        try await quick.prepareForTermination(); try await canvas.close(); try await store.close()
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

    @Test func switchingCategoryDuringGenerationPreservesSubmittingCategory() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let submitted = try #require(quick.draft)
        quick.start()
        quick.selectCategory(.image)
        quick.select(operationID: "d.image.generate", modelID: "image:fixture")
        let image = try #require(quick.draft)
        quick.setParameter("promptText", value: .text("图像草稿"), draftID: image.id)
        await quick.waitForCompletion()
        #expect(quick.category == .image)
        #expect(quick.visibleRuns.isEmpty)
        #expect(quick.state.runs.last?.draft == submitted)
        #expect(quick.state.runs.last?.status == .completed)
        #expect(await engine.requests.count == 1)
        quick.selectCategory(.text)
        #expect(quick.visibleRuns.count == 1)
        quick.selectCategory(.image)
        #expect(quick.draft?.node.parameters["promptText"] == .text("图像草稿"))
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func cancelBeforeAdmissionDoesNotSubmitAndCanRunAgain() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.start(); await quick.cancel()
        #expect(await engine.requests.isEmpty)
        #expect(quick.state.runs.last?.status == .cancelled)
        #expect(!quick.isRunning)
        quick.start(); await quick.waitForCompletion()
        #expect(await engine.requests.count == 1)
        #expect(quick.state.runs.last?.status == .completed)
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

    @Test func crossProjectAssetCanCreateEmptyCanvasInOneUndoWithoutInference() async throws {
        let (destination, engine, quick, canvas) = try await fixture()
        let source = try await ProjectStore.create(at: destination.rootURL.deletingLastPathComponent()
            .appendingPathComponent("source.dproject"), name: "source")
        let original = try await source.publishWorkflowAsset(data: Data("原件 👩🏽‍🎨".utf8),
            mediaType: "text/plain", name: "original", operationID: "d.asset.import")
        let before = await source.snapshot()
        #expect(canvas.graphs.isEmpty)
        let target = try #require(canvas.canvasInsertionTarget())
        #expect(target.rootID == nil)
        // This is the same copy + captured insertion path used by the shared-library drop.
        let copied = try await destination.copyWorkflowAsset(original.record.reference, from: source)
        try await canvas.insertQuickResult(copied, target: target, x: 200, y: 180)
        #expect(canvas.graphs.count == 1 && canvas.graph?.nodes.count == 1)
        #expect(canvas.graph?.nodes.first?.assetReference == copied)
        #expect(await source.snapshot() == before)
        #expect(try await source.workflowData(original.record.reference) == Data("原件 👩🏽‍🎨".utf8))
        canvas.undo()
        #expect(canvas.graphs.isEmpty && !canvas.canUndo)
        // Empty -> edited -> empty does not make an old asynchronous destination valid again.
        #expect(!canvas.isCurrent(target))
        await #expect(throws: (any Error).self) { try await canvas.insertQuickResult(copied, target: target) }
        let empty = try #require(canvas.canvasInsertionTarget())
        let invalid = WorkflowAssetReference(projectID: copied.projectID, assetID: UUID(), kind: .text, sha256: copied.sha256)
        await #expect(throws: (any Error).self) { try await canvas.insertQuickResult(invalid, target: empty) }
        #expect(canvas.graphs.isEmpty && !canvas.canUndo)
        try await canvas.saveExplicitEdits()
        await canvas.load()
        let localTarget = try #require(canvas.canvasInsertionTarget())
        await canvas.addAssetNode(projectID: copied.projectID, assetID: copied.assetID,
            x: 80, y: 90, target: localTarget)
        #expect(canvas.graphs.count == 1 && canvas.graph?.nodes.count == 1)
        #expect(canvas.graph?.nodes.first?.assetReference == copied)
        canvas.undo()
        #expect(canvas.graphs.isEmpty && !canvas.canUndo)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await source.close(); try await destination.close()
    }

    @Test func referenceAutoFitSurvivesBothSettingsTransfersAndAColdReopen() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let png = try PNGFixture.png()
        let reference = try await store.importWorkflowPNG(png, name: "Reference").record.reference
        var originals = [QuickDraft]()
        for operation in ["d.image.generate", WorkflowModelRoutes.fluxDev] {
            let definition = try #require(WorkflowRegistry.standard.operation(operation)?.definition)
            let field = try #require(definition.fields.first { $0.id == "referenceAutoFit" })
            #expect(field.defaultValue == .flag(false))
            quick.select(operationID: operation, modelID: "image:fixture")
            let id = try #require(quick.draft?.id)
            quick.setParameter("promptText", value: .text("reference"), draftID: id)
            quick.setInput("ref", value: .asset(reference), draftID: id)
            quick.setParameter("referenceAutoFit", value: .flag(true), draftID: id)
            quick.setInput("ref", value: nil, draftID: id)
            let draft = try #require(quick.draft)
            canvas.addBlankGraph()
            let target = try #require(canvas.canvasInsertionTarget())
            try await canvas.insertQuickSettings(draft, target: target)
            let copied = try #require(canvas.selectedNode)
            #expect(copied.parameters["referenceAutoFit"] == .flag(true))
            originals.append(draft)
            #expect(quick.useSettings(copied))
            #expect(quick.draft?.node.parameters["referenceAutoFit"] == .flag(true))
            #expect(quick.draft?.inputs["ref"] == nil)
            let restoredID = try #require(quick.draft?.id)
            quick.setInput("ref", value: .asset(reference), draftID: restoredID)
            quick.setInput("ref", value: nil, draftID: restoredID)
            #expect(quick.draft?.node.parameters["referenceAutoFit"] == .flag(true))
            quick.setInput("ref", value: .asset(reference), draftID: restoredID)
        }
        try await quick.flush()
        try await canvas.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let state = try await reopened.quickCreationState()
        let workflow = try await reopened.workflowState()
        let archive = try #require(workflow.archive)
        let savedNodes = archive.graphs.flatMap(\.nodes)
        let drafts = state.drafts.filter { WorkflowModelRoutes.isImage($0.node.operationID) }
        #expect(drafts.count == 4)
        for original in originals { #expect(drafts.contains(original)) }
        for draft in drafts where !originals.contains(draft) {
            #expect(savedNodes.first { $0.operationID == draft.node.operationID }?.parameters["referenceAutoFit"] == .flag(true))
            #expect(draft.node.parameters["referenceAutoFit"] == .flag(true))
            #expect(draft.inputs["ref"] == .asset(reference))
            let attempt = try #require(QuickGenerationController.captureNewAttempts(draft, nextSeed: { 42 }).first)
            #expect(attempt.node.parameters["referenceAutoFit"] == .flag(true))
            #expect(attempt.inputs["ref"] == .asset(reference))
        }
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
    }

    @Test(arguments: [true, false]) func firstQuickInsertionOwnsItsGraph(settings: Bool) async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let empty = try #require(canvas.canvasInsertionTarget())
        #expect(empty.rootID == nil)
        if settings {
            quick.setInput("content", value: .data(.text("body")), draftID: try #require(quick.draft?.id))
            try await canvas.insertQuickSettings(try #require(quick.draft), target: empty)
        } else {
            try await canvas.insertQuickValue(.text("body"), target: empty)
        }
        #expect(canvas.graph?.nodes.count == (settings ? 2 : 1))
        canvas.undo()
        #expect(canvas.graphs.isEmpty)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    // Decode independently of any new Store API so this fixture also builds on R4.
    private struct StoredCollections: Decodable {
        struct Entry: Decodable {
            struct Target: Decodable {
                let operationID: UUID
                let instanceID: UUID
                let sourceInstanceID: UUID
                let source: WorkflowAssetReference
            }
            let target: Target
            let destination: WorkflowAssetReference
            let saved: Bool
        }
        let quickCollections: [Entry]?
        init(_ archive: WorkflowArchive) throws {
            self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(archive))
        }
    }

    // S08: the card disappears after publication. A view-only receipt loses the operation
    // on cold open, and replaying the source copy fails when the source is closed.
    @Test func r5RetainedCollectionSurvivesColdOpenWithoutSource() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, engine, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let parent = try await source.publishWorkflowAsset(data: Data("input".utf8), mediaType: "text/plain",
            name: "Input", operationID: "d.asset.import")
        let generation = InferenceRequest(model: .init(directory: source.rootURL), input: .text(.init(prompt: "request")))
        let output = try await source.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", parents: [parent.record.reference], operationID: "d.model.language", request: generation)
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        var checks = 0
        let lost = await canvas.collectResult(action, from: source, isCurrent: { checks += 1; return checks < 3 })
        guard case .failed(_, _, true) = lost else { Issue.record("Expected a retained copy"); return }
        let assets = await destination.snapshot().assets
        #expect(assets.count == 2)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
        let store = try await ProjectStore.open(at: destination.rootURL)
        let session = WorkbenchSession(engine: engine, backendID: "fixture",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {},
            validateModel: { _ in }, textBackendID: "fixture.text")
        let reopened = WorkflowController(services: WorkflowServices(store: store, session: session) { _, _ in
            throw WorkflowIssue("Unexpected inference")
        })
        await reopened.load()
        let before = try #require(try await store.workflowState().archive)
        let pending = try StoredCollections(before).quickCollections?.first
        #expect(pending?.target.operationID == action.operationID && pending?.saved == false)
        #expect(pending?.target.instanceID == target.effectiveInstanceID)
        #expect(pending?.target.sourceInstanceID == origin.effectiveInstanceID)
        #expect(pending?.target.source == action.source)
        let retained = try #require(before.assets.first { $0.reference.assetID == output.asset.id })
        #expect(retained.request == generation && retained.parents.count == 1)
        let upstream = try #require(retained.parents.first)
        #expect(try await store.workflowData(upstream) == Data("input".utf8))
        guard case .saved(let request, let copy, true) = await lost.retryCollection(in: reopened, from: source, isCurrent: { true }) else {
            Issue.record("Retry depended on closed source"); return
        }
        #expect(request == action && reopened.isCollected(.asset(copy)))
        #expect(copy == retained.reference && pending?.destination == copy)
        let after = try #require(try await store.workflowState().archive)
        #expect(after.assets == before.assets)
        let saved = try StoredCollections(after).quickCollections
        #expect(saved?.count == 1 && saved?.first?.saved == true)
        #expect(saved?.first?.target.operationID == action.operationID && saved?.first?.destination == copy)
        #expect(try await store.workflowData(copy) == Data("answer".utf8))
        try await reopened.undoCollection()
        #expect(!reopened.isCollected(.asset(copy)))
        if case .saved = await lost.retryCollection(in: reopened, from: source, isCurrent: { true }) {
            Issue.record("Stale retry reversed undo")
        }
        #expect(await store.snapshot().assets == assets)
        #expect(reopened.graphs.isEmpty && !reopened.canUndoCollection)
        try await reopened.close(); try await store.close()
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
        let forged = WorkflowController.CollectionReceipt.failed(action, WorkflowIssue("Unknown"), copyRetained: true)
        if case .saved = await forged.retryCollection(in: canvas, from: source, isCurrent: { true }) {
            Issue.record("Unregistered operation created a new copy")
        }
        #expect(await destination.snapshot() == target)
        #expect(canvas.graphs.isEmpty && !canvas.canUndoCollection)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    // S07: a collision on parent two used to register parent one without the result.
    @Test func r5CollectionParentConflictCannotPartiallyPublish() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let first = try await source.publishWorkflowAsset(data: Data("one".utf8), mediaType: "text/plain",
            name: "Input", operationID: "d.asset.import")
        let second = try await source.publishWorkflowAsset(data: Data("two".utf8), mediaType: "text/plain",
            name: "Input", operationID: "d.asset.import")
        _ = try await destination.publishWorkflowAsset(data: Data("other".utf8), mediaType: "text/plain",
            name: "Input", operationID: "d.asset.import", assetID: second.asset.id)
        let output = try await source.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", parents: [first.record.reference, second.record.reference], operationID: "d.model.language")
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        let result = await canvas.collectResult(action, from: source, isCurrent: { true })
        guard case .failed(_, _, false) = result else { Issue.record("Partial publication"); return }
        #expect(await destination.snapshot() == target)
        for asset in [first.asset, output.asset] {
            #expect(!FileManager.default.fileExists(atPath: destination.rootURL.appendingPathComponent(asset.relativePath).path))
        }
        #expect(try Data(contentsOf: destination.rootURL.appendingPathComponent(second.asset.relativePath)) == Data("other".utf8))
        #expect(canvas.graphs.isEmpty && !canvas.canUndoCollection)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    #if DEBUG
    // The old recursive copy leaves remapped JSON at the final path. A new
    // parent UUID then makes the second attempt conflict with its own bytes.
    @Test(arguments: [false, true])
    func r5CollectionCancellationReclaimsOnlyOwnedMusicFiles(replaceChord: Bool) async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let raw = Data("already here".utf8)
        let input = try await source.publishWorkflowAsset(data: raw, mediaType: "text/plain",
            name: "Input", operationID: "d.asset.import")
        let notes = WorkflowNoteSequence(clock: .seconds, notes: [], duration: 1, sources: [input.record.reference])
        let first = try await source.publishWorkflowAsset(data: JSONEncoder().encode(notes.datum()),
            mediaType: WorkflowMediaFormat.noteType, name: "Notes", parents: notes.sources, operationID: "d.asset.import")
        let chords = WorkflowChordTrack(chords: [], duration: 1, sources: [first.record.reference])
        let output = try await source.publishWorkflowAsset(data: JSONEncoder().encode(chords.datum()),
            mediaType: WorkflowMediaFormat.chordType, name: "Chords", parents: chords.sources, operationID: "d.asset.import")
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        let existing = destination.rootURL.appendingPathComponent(input.asset.relativePath)
        let noteFile = destination.rootURL.appendingPathComponent(first.asset.relativePath)
        let chordFile = destination.rootURL.appendingPathComponent(output.asset.relativePath)
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try raw.write(to: existing)
        let cancelled = await ProjectStore.collectionFault.withValue({ _, checkpoint in
            guard case .beforeManifest = checkpoint else { return }
            _ = try Data(contentsOf: noteFile)
            let remapped = try Data(contentsOf: chordFile)
            // Same bytes, new inode. Rollback must spare it, and a fresh
            // attempt must reproduce the embedded parent version exactly.
            if replaceChord { try remapped.write(to: chordFile, options: .atomic) }
            throw CancellationError()
        }) {
            await canvas.collectResult(action, from: source, isCurrent: { true })
        }
        guard case .cancelled = cancelled else { Issue.record("Expected cancellation before manifest"); return }
        #expect(await destination.snapshot() == target)
        #expect(try Data(contentsOf: existing) == raw)
        #expect(!FileManager.default.fileExists(atPath: noteFile.path))
        #expect(FileManager.default.fileExists(atPath: chordFile.path) == replaceChord)
        guard case .saved(_, let copied, _) = await canvas.collectResult(action, from: source, isCurrent: { true }) else {
            Issue.record("Remapped data blocked retry"); return
        }
        let chordData = try await destination.workflowData(copied)
        let track = try WorkflowChordTrack(datum: JSONDecoder().decode(WorkflowDatum.self, from: chordData))
        let noteRef = try #require(track.sources.first)
        let noteData = try await destination.workflowData(noteRef)
        let sequence = try WorkflowNoteSequence(datum: JSONDecoder().decode(WorkflowDatum.self, from: noteData))
        let parent = try #require(sequence.sources.first)
        #expect(try await destination.workflowData(parent) == raw)
        #expect(await destination.snapshot().assets.count == 3)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    // A post-rename error must reconcile the precise pending manifest. Only
    // the registration commit can advance Undo when the copy was initially hidden.
    @Test(arguments: [false, true])
    func r5CollectionInterruptedAfterRename(registering: Bool) async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let bytes = Data("answer".utf8)
        let output = try await source.publishWorkflowAsset(data: bytes, mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        let result = await confirmation("Interrupted after the selected rename") { injected in
            await ProjectStore.collectionFault.withValue({ registration, checkpoint in
                if registration == registering, case .manifestPublished = checkpoint {
                    injected()
                    throw CancellationError()
                }
            }) {
                await canvas.collectResult(action, from: source, isCurrent: { true })
            }
        }
        let published = await destination.snapshot()
        #expect(published.assets.count == 1)
        let before = try #require(try await destination.workflowState().archive)
        let record = try #require(try StoredCollections(before).quickCollections?.first)
        #expect(record.target.operationID == action.operationID && record.saved == registering)
        #expect(try await destination.workflowData(record.destination) == bytes)
        try await quick.flush(); try await source.close()
        if registering {
            guard case .saved(_, let copy, _) = result else { Issue.record("Lost saved receipt"); return }
            #expect(copy == record.destination)
        } else {
            guard case .failed(_, _, true) = result else { Issue.record("Lost retained receipt"); return }
            #expect(!canvas.canUndoCollection)
            guard case .saved(_, let copy, true) = await result.retryCollection(in: canvas, from: source, isCurrent: { true }) else {
                Issue.record("Retried copy from closed source"); return
            }
            #expect(copy == record.destination)
        }
        #expect(try await destination.workflowState().archive?.assets == before.assets)
        #expect(canvas.isCollected(.asset(record.destination)) && canvas.canUndoCollection)
        try await canvas.undoCollection()
        #expect(!canvas.canUndoCollection && !canvas.isCollected(.asset(record.destination)))
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }
    @Test(arguments: [false, true])
    func r5CollectionRevalidatesParentsBeforeRegistration(replaceParent: Bool) async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let input = try await source.publishWorkflowAsset(data: Data("source".utf8), mediaType: "text/plain",
            name: "Input", operationID: "d.value.input")
        let output = try await source.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", parents: [input.record.reference], operationID: "d.model.language")
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        let file = destination.rootURL.appendingPathComponent((replaceParent ? input : output).asset.relativePath)
        let result = await confirmation("Changed only after the copy succeeded") { injected in
            await ProjectStore.collectionFault.withValue({ registering, checkpoint in
                guard registering, case .beforeManifest = checkpoint else { return }
                try Data("change".utf8).write(to: file, options: .atomic)
                injected()
            }) {
                await canvas.collectResult(action, from: source, isCurrent: { true })
            }
        }
        guard case .failed(_, _, true) = result else { Issue.record("Changed copy reported saved"); return }
        let archive = try #require(try await destination.workflowState().archive)
        let record = try #require(try StoredCollections(archive).quickCollections?.first)
        #expect(!record.saved && !canvas.canUndoCollection)
        #expect(try Data(contentsOf: file) == Data("change".utf8))
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    // Equivalent decoded JSON is insufficient evidence of our own rename.
    @Test func r5CollectionDifferentManifestBytesAfterRenameStayUnconfirmed() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        try await targetQuick.flush()
        let bytes = Data("answer".utf8)
        let output = try await source.publishWorkflowAsset(data: bytes, mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let origin = await source.snapshot(), target = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        let manifest = destination.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let result = await ProjectStore.collectionFault.withValue({ registering, checkpoint in
            guard registering, case .manifestPublished = checkpoint else { return }
            var changed = try Data(contentsOf: manifest)
            changed.append(0x20)
            try changed.write(to: manifest, options: .atomic)
            throw CancellationError()
        }) {
            await canvas.collectResult(action, from: source, isCurrent: { true })
        }
        guard case .failed(_, _, false) = result else { Issue.record("Confirmed another writer's bytes"); return }
        #expect(try Data(contentsOf: manifest).last == 0x20)
        #expect(try Data(contentsOf: destination.rootURL.appendingPathComponent(output.asset.relativePath)) == bytes)
        #expect(!canvas.canUndoCollection)
        try await quick.flush(); try await source.close()
        try await canvas.prepareForClose(discardEdits: true)
        canvas.deactivateAfterClose()
        try await destination.close(preserveExternalChanges: true)
    }
    #endif

    // A second operation on an already visible copy is saved at the first
    // commit. Losing the card immediately afterwards must not offer retry.
    @Test func r5CollectionAlreadySavedWhenCardDisappears() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let output = try await source.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let origin = await source.snapshot(), target = await destination.snapshot()
        func action() -> WorkflowController.CollectionTarget {
            .init(instanceID: target.effectiveInstanceID, name: target.name,
                  sourceInstanceID: origin.effectiveInstanceID, source: output.record.reference)
        }
        guard case .saved(_, let copy, _) = await canvas.collectResult(action(), from: source, isCurrent: { true }) else {
            Issue.record("Missing first collection"); return
        }
        var checks = 0
        let second = action()
        let result = await canvas.collectResult(second, from: source, isCurrent: { checks += 1; return checks < 3 })
        guard case .saved(let request, let same, true) = result else { Issue.record("Saved reported as retained"); return }
        #expect(request == second && same == copy)
        #expect(await destination.snapshot().assets.count == 1)
        try await canvas.undoCollection()
        #expect(!canvas.canUndoCollection && !canvas.isCollected(.asset(copy)))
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

    @Test func r5LocalCollectionPersistsOperationWithoutDuplicatingAsset() async throws {
        let (store, _, quick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let output = try await store.publishWorkflowAsset(data: Data("answer".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let target = await store.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: target.effectiveInstanceID, name: target.name,
            sourceInstanceID: target.effectiveInstanceID, source: output.record.reference)
        guard case .saved = await canvas.collectResult(action, from: store, isCurrent: { true }) else {
            Issue.record("Local collection failed"); return
        }
        try await quick.flush(); try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let archive = try #require(try await reopened.workflowState().archive)
        let entry = try StoredCollections(archive).quickCollections?.first
        #expect(entry?.target.operationID == action.operationID && entry?.saved == true)
        #expect(entry?.target.source == output.record.reference && entry?.destination == output.record.reference)
        #expect(archive.assets == [output.record] && archive.graphs.isEmpty)
        try await reopened.close()
    }

    @Test func quickCollectionSameInstanceReusesVersionAndUndoesOnce() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let published = try await store.publishWorkflowAsset(data: Data("result".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let reference = published.record.reference
        let manifest = await store.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: manifest.effectiveInstanceID, name: manifest.name,
            sourceInstanceID: manifest.effectiveInstanceID, source: reference)
        let cancelled = await canvas.collectResult(action, from: store, isCurrent: { false })
        #expect(cancelled.target == action)
        #expect(cancelled.viewDestination(in: manifest) == nil)
        #expect(cancelled.retryTarget(source: manifest, reference: reference, destination: manifest) == nil)
        #expect(await store.snapshot() == manifest)
        for _ in 0..<2 {
            let result = await canvas.collectResult(action, from: store, isCurrent: { true })
            guard case .saved(_, _, true) = result else { Issue.record("Expected same-store reuse"); return }
            #expect(result.viewDestination(in: manifest) == reference)
            #expect(result.retryTarget(source: manifest, reference: reference, destination: manifest) == nil)
            #expect(canvas.isCollected(.asset(reference)))
        }
        try await canvas.undoCollection()
        #expect(!canvas.isCollected(.asset(reference)))
        #expect(!canvas.canUndoCollection && canvas.graphs.isEmpty)
        #expect(await store.snapshot().assets == manifest.assets)
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test(arguments: [false, true])
    func quickCollectionSaveConflictProtectsUndoAndReusesCopyWhenSafe(hasUndo: Bool) async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let existing = try await destination.publishWorkflowAsset(data: Data("other".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        if hasUndo {
            try await canvas.setCollected([.asset(existing.record.reference)], collected: true,
                                          owner: try #require(canvas.assetLibraryOwner))
        }
        let baseline = try #require(canvas.assetCollection)
        let otherEdit = try await destination.setAssetCollection([.asset(existing.record.reference)],
            collected: !hasUndo, expected: baseline)
        let published = try await source.publishWorkflowAsset(data: Data("new".utf8), mediaType: "text/plain",
            name: "Result", operationID: "d.model.language")
        let origin = await source.snapshot(), manifest = await destination.snapshot()
        let action = WorkflowController.CollectionTarget(instanceID: manifest.effectiveInstanceID, name: manifest.name,
            sourceInstanceID: origin.effectiveInstanceID, source: published.record.reference)
        let failure = await canvas.collectResult(action, from: source, isCurrent: { true })
        guard case .failed(let target, let issue, let published) = failure else {
            Issue.record("Stale collection metadata was accepted"); return
        }
        #expect(published)
        #expect(target == action && issue.code == "project.failure.assetLibraryChangedBeforeSave")
        let retained = await destination.snapshot()
        #expect(retained.assets.count == 2 && failure.viewDestination(in: retained) == nil)
        #expect(try await destination.workflowState().archive?.assetCollection == otherEdit)
        #expect(failure.retryTarget(source: origin, reference: action.source, destination: retained) == action)
        let result = await failure.retryCollection(in: canvas, from: source, isCurrent: { true })
        if hasUndo {
            guard case .failed(let original, let problem, true) = result else { Issue.record("Replaced undo state"); return }
            #expect(original == action && problem.code == "quick.collect.reopen")
            #expect(canvas.canUndoCollection && canvas.assetCollection == baseline)
            #expect(try await destination.workflowState().archive?.assetCollection == otherEdit)
        } else {
            guard case .saved(_, let copy, true) = result else { Issue.record("Expected retained copy"); return }
            #expect(result.viewDestination(in: retained) == copy && copy.assetID == action.source.assetID)
            #expect(canvas.isCollected(.asset(copy)) && canvas.isCollected(.asset(existing.record.reference)))
        }
        #expect(await destination.snapshot().assets == retained.assets)
        #expect(canvas.graphs.isEmpty)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    @Test(arguments: [3, 4]) func collectionTargetLostAfterPublicationIsRecoverable(_ invalidAt: Int) async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let published = try await source.publishWorkflowAsset(data: Data("same name".utf8), mediaType: "text/plain",
                                                               name: "Result", operationID: "d.asset.import")
        let metadata = await destination.snapshot()
        let origin = await source.snapshot()
        #expect(metadata.name == origin.name && metadata.effectiveInstanceID != origin.effectiveInstanceID)
        let action = WorkflowController.CollectionTarget(instanceID: metadata.effectiveInstanceID, name: metadata.name,
            sourceInstanceID: origin.effectiveInstanceID, source: published.record.reference)
        guard case .cancelled = await canvas.collectResult(action, from: source, isCurrent: { false }) else {
            Issue.record("Stale request advanced"); return
        }
        #expect(await destination.snapshot() == metadata)
        var probes = 0
        let result = await canvas.collectResult(action, from: source, isCurrent: {
            probes += 1
            return probes < invalidAt
        })
        guard case .failed(let target, let error, true) = result else {
            Issue.record("A published file was reported as a no-op cancellation"); return
        }
        #expect(error.code == "workflow.issue.collectionCopyRetained")
        #expect(target.operationID == action.operationID)
        let retained = await destination.snapshot()
        #expect(retained.assets.count == 1)
        #expect(result.viewDestination(in: retained) == nil)
        var replacement = retained
        replacement.instanceID = UUID()
        #expect(result.retryTarget(source: origin, reference: action.source, destination: replacement) == nil)
        replacement = retained
        replacement.name += " renamed"
        #expect(result.retryTarget(source: origin, reference: action.source, destination: replacement) == nil)
        var otherSource = origin
        otherSource.instanceID = UUID()
        #expect(result.retryTarget(source: otherSource, reference: action.source, destination: retained) == nil)
        let changedVersion = WorkflowAssetReference(projectID: origin.id, assetID: action.source.assetID,
            kind: action.source.kind, sha256: action.source.sha256)
        #expect(result.retryTarget(source: origin, reference: changedVersion, destination: retained) == nil)
        let retry = try #require(result.retryTarget(source: origin, reference: action.source, destination: retained))
        #expect(retry == action)
        guard case .saved(_, let copy, true) = await result.retryCollection(in: canvas, from: source, isCurrent: { true }) else {
            Issue.record("Retry did not reuse the committed copy"); return
        }
        #expect(canvas.isCollected(.asset(copy)))
        #expect(await destination.snapshot().assets.count == 1)
        #expect(canvas.graphs.isEmpty)
        try await quick.flush(); try await source.close()
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
    }

    @Test func collectionReceiptPinsInstanceAcrossSameNameProjectsAndSourceClose() async throws {
        let (source, _, quick, _) = try await fixture()
        let (destination, _, targetQuick, canvas) = try await fixture()
        await canvas.initializeAssetCollection()
        let published = try await source.publishWorkflowAsset(data: Data("same name".utf8), mediaType: "text/plain",
                                                               name: "Result", operationID: "d.asset.import")
        let metadata = await destination.snapshot()
        let origin = await source.snapshot()
        #expect(metadata.name == origin.name && metadata.effectiveInstanceID != origin.effectiveInstanceID)
        let action = WorkflowController.CollectionTarget(instanceID: metadata.effectiveInstanceID, name: metadata.name,
            sourceInstanceID: origin.effectiveInstanceID, source: published.record.reference)
        guard case .cancelled = await canvas.collectResult(action, from: source, isCurrent: { false }) else {
            Issue.record("Stale request advanced"); return
        }
        #expect(await destination.snapshot() == metadata)
        let result = await canvas.collectResult(action, from: source, isCurrent: { true })
        guard case .saved(let receipt, let copy, false) = result else {
            Issue.record("Explicit cross-project collection failed"); return
        }
        #expect(receipt.operationID == action.operationID && copy.projectID == metadata.id)
        #expect(canvas.isCollected(.asset(copy)))
        guard case .saved(_, let again, true) = await canvas.collectResult(action, from: source, isCurrent: { true }) else {
            Issue.record("Duplicate submission created a second copy"); return
        }
        #expect(again == copy && canvas.graphs.isEmpty)
        try await quick.flush(); try await source.close()
        #expect(try await destination.workflowData(copy) == Data("same name".utf8))
        try await targetQuick.flush(); try await canvas.close(); try await destination.close()
        let reopened = try await ProjectStore.open(at: destination.rootURL)
        let restored = await reopened.snapshot()
        var sameNameClone = restored
        sameNameClone.instanceID = UUID()
        #expect(result.viewDestination(in: sameNameClone) == nil)
        #expect(result.viewDestination(in: origin) == nil)
        let route = try #require(result.viewDestination(in: restored))
        #expect(route == copy && route.version != action.source.version)
        let content = try await reopened.readOnlyAsset(id: route.assetID, reference: route)
        #expect(content.token.instanceID == receipt.instanceID && content.token.registeredReference == copy)
        #expect(content.data == Data("same name".utf8))
        let archive = try #require(try await reopened.workflowState().archive)
        #expect(archive.assetCollection?.contains(.asset(route)) == true)
        #expect(archive.graphs.isEmpty && restored.assets.count == 1)
        try await reopened.close()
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

    @Test(arguments: ["d.music.generate", WorkflowModelRoutes.ace])
    func complexAudioDraftColdReadAndExactWorkflowTransfer(operation: String) async throws {
        let (store, engine, quick, canvas) = try await fixture()
        var node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
        node.parameters["modelID"] = .text("fixture:audio-exact")
        let inputs: [String: WorkflowValue]
        if operation == "d.music.generate" {
            inputs = ["notes": .data(try WorkflowNoteSequence(clock: .seconds, notes: [], duration: 4).datum())]
            node.parameters["durationFrames"] = .integer(123)
        } else {
            let bytes = try WorkflowMusicPrograms.render(sequence: .init(clock: .seconds, notes: [], duration: 1), sampleRate: 48000)
            let ref = try await store.publishWorkflowAsset(data: bytes, mediaType: "audio/wav", name: "source", operationID: "d.asset.import").record.reference
            inputs = ["source": .asset(ref), "reference": .asset(ref)]
            node.parameters["mode"] = .text("cover")
            node.parameters["coverStrength"] = .decimal(0.6)
        }
        quick.useSettings(node, inputs: inputs)
        let original = try #require(quick.draft)
        #expect(!quick.canStart); #expect(quick.audioRequiresWorkflow)
        try await quick.flush()
        #expect(try await store.quickCreationState().drafts.contains(original))
        canvas.addBlankGraph(); let target = try #require(canvas.canvasInsertionTarget())
        try await canvas.insertQuickSettings(original, target: target)
        let transferred = try #require(canvas.graph?.nodes.first(where: { $0.operationID == operation }))
        #expect(transferred.parameters == original.node.parameters)
        #expect(canvas.graph?.connections.filter { $0.targetNode == transferred.id }.count == inputs.count)
        #expect(quick.draft == original); #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.quickCreationState().drafts.contains(original))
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

    @Test func unknownStateAndSameRevisionExternalEditNeverOverwritten() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let original = try Data(contentsOf: file)
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["futureMeaning"] = "must survive"
        let unknown = try JSONSerialization.data(withJSONObject: object)
        try unknown.write(to: file)
        let readOnly = QuickGenerationController(store: store, makeServices: { throw WorkflowIssue("must not run") })
        await readOnly.load()
        #expect(!readOnly.isLoaded)
        try await readOnly.prepareForTermination()
        #expect(try Data(contentsOf: file) == unknown)
        await #expect(throws: (any Error).self) { try await quick.flush() }
        #expect(try Data(contentsOf: file) == unknown)
        #expect(quick.saveIssue != nil && !quick.canStart)
        #expect(quick.saveIssueCode != nil)
        // Controlled fixture restores its own bytes; this is not a recovery path for user data.
        try original.write(to: file)
        await quick.retrySave(); #expect(quick.saveIssue == nil && quick.saveIssueCode == nil && quick.saveIssueArguments.isEmpty)
        let before = try Data(contentsOf: file)
        let modified = Data(String(decoding: before, as: UTF8.self).replacingOccurrences(of: "重写这段话", with: "外部修改内容").utf8)
        try modified.write(to: file)
        await #expect(throws: (any Error).self) { try await quick.flush() }
        #expect(try Data(contentsOf: file) == modified)
        try await canvas.close(); try await store.close()
    }

    @Test func metadataAndDraftEditsCannotChangeFrozenRun() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.start()
        quick.setParameter("task", value: .text("下一次内容"), draftID: try #require(quick.draft?.id))
        await quick.waitForCompletion()
        #expect(quick.state.runs.last?.draft.node.parameters["task"] == .text("重写这段话"))
        #expect(quick.draft?.node.parameters["task"] == .text("下一次内容"))
        let requests = await engine.requests
        #expect(requests.count == 1)
        try await quick.flush(); try await canvas.close(); try await store.close()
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

    @Test(arguments: [false, true])
    func controllerConflictRetainsDraftAndNewLoadAdoptsOnlyItsOwnBaseline(useBackup: Bool) async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let initial = quick.state
        let draftID = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text("unsaved local draft"), draftID: draftID)
        let localDraft = quick.draft
        var external = initial; external.textPresentation = .single
        external.drafts[0].node.parameters["task"] = .text("external same revision")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(external)
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        try bytes.write(to: file)
        if useBackup { _ = try await store.backupPlan() }
        else { _ = try await store.quickCreationState() }
        // A deliberate new controller load may adopt external bytes, without granting
        // that authorization to the old controller or the legacy Store caller.
        let newest = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
        await newest.load()
        #expect(newest.isLoaded && newest.state == external)
        await #expect(throws: ProjectStoreError.externalModification) { try await quick.flush() }
        #expect(quick.draft == localDraft && quick.saveIssue != nil && !quick.canStart)
        #expect(try Data(contentsOf: file) == bytes)
        let plan = try await store.backupPlan()
        #expect(plan.files.first { $0.relativePath == "quick-creation.json" }?.data == bytes)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(initial, expectedRevision: initial.revision)
        }
        try await newest.flush()
        #expect(newest.state.revision == external.revision)
        #expect(try Data(contentsOf: file) == bytes)
        newest.setParameter("task", value: .text("first explicit edit"), draftID: draftID)
        try await newest.flush()
        #expect(newest.state.revision == external.revision + 1)
        let adopted = try Data(contentsOf: file)
        newest.setParameter("task", value: .text("second explicit edit"), draftID: draftID)
        try await newest.flush() // Continuous saves advance this writer's own token.
        #expect(newest.state.revision == external.revision + 2 && newest.saveIssue == nil)
        #expect(adopted != (try Data(contentsOf: file)))
        await #expect(throws: ProjectStoreError.externalModification) { try await quick.flush() }
        #expect(quick.draft == localDraft && quick.saveIssue != nil)
        try await canvas.close(); try await store.close()
    }

    @Test func closingEmptyQuickDoesNotCreateAFileOrAdoptTheFirstWriter() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("NoEdits-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: folder.appendingPathComponent("New.dproject"), name: "New")
        let first = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
        let stale = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
        await first.load(); await stale.load()
        try #require(first.isLoaded && stale.isLoaded)
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        try await first.prepareForTermination()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        first.select(operationID: "d.model.language", modelID: "text:A")
        try await first.flush()
        #expect(first.state.revision == 1 && FileManager.default.fileExists(atPath: file.path))
        await #expect(throws: ProjectStoreError.externalModification) { try await stale.prepareForTermination() }
        try await store.close()
    }

    @Test func twentyUneditedQuickClosuresDoNotWriteOrAdoptAnotherOwnersRevision() async throws {
        let (store, _, first, canvas) = try await fixture()
        try await first.flush()
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let bytes = try Data(contentsOf: file)
        let identity = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        for _ in 0..<20 {
            let other = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
            await other.load()
            try #require(other.isLoaded)
            try await other.prepareForTermination()
        }
        #expect(try Data(contentsOf: file) == bytes)
        let finalIdentity = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        #expect(try #require(identity).isEqual(finalIdentity))
        let next = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
        await next.load()
        next.setParameter("task", value: .text("one change"), draftID: try #require(next.draft?.id))
        try await next.prepareForTermination()
        #expect(next.state.revision == first.state.revision + 1)
        await #expect(throws: ProjectStoreError.externalModification) { try await first.prepareForTermination() }
        #expect(try await store.quickCreationState().drafts.first?.node.parameters["task"] == .text("one change"))
        let id = try #require(next.draft?.id)
        for text in ["é", "e\u{301}"] {
            next.setParameter("task", value: .text(text), draftID: id)
            try await next.flush()
            let raw = try #require(try await store.quickCreationState().drafts.first?.node.parameters["task"]?.string)
            #expect(Array(raw.utf8) == Array(text.utf8))
        }
        try await canvas.close(); try await store.close()
    }

    @Test func twoLoadedControllersCannotSaveEachOthersRevision() async throws {
        let (store, _, first, canvas) = try await fixture()
        try await first.flush()
        let second = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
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
        let next = QuickGenerationController(store: reopened) { throw WorkflowIssue("No inference") }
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

    @Test func r5UnrunDraftMissingReferenceCannotAuthorizeRemoval() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let loaded = try await store.loadQuickCreationStateForWriting()
        var isolated = loaded.state
        let missing = WorkflowAssetReference(projectID: await store.snapshot().id, assetID: UUID(),
            kind: .image, sha256: String(repeating: "a", count: 64))
        isolated.drafts[0].inputs["ref"] = .asset(missing)
        await #expect(throws: (any Error).self) {
            _ = try await store.quickRunBackupPlan(isolated, token: loaded.token)
        }
        #expect(try await store.quickCreationState() == loaded.state)
        try await canvas.close(); try await store.close()
    }

    @Test func takeoutIgnoresUnrelatedUnavailableAssetAndKeepsSelectedResult() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.start(); await quick.waitForCompletion()
        let selected = try #require(quick.state.runs.first)
        let root = store.rootURL.deletingLastPathComponent()
        let unrelated = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "offline", operationID: "d.asset.import").record.reference
        let file = try #require(await store.snapshot().assets.first { $0.id == unrelated.assetID })
        let source = try await store.assetURL(for: file)
        let isolated = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: source, to: isolated)
        defer { try? FileManager.default.moveItem(at: isolated, to: source) }
        #expect(try await store.backupPlan().missing.isEmpty == false)
        let backup = root.appendingPathComponent("selected.dbackup")
        try await quick.archiveRun(selected.id, to: backup) { false }
        let project = root.appendingPathComponent("independent.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: project)
        let recovered = try await ProjectStore.open(at: project)
        #expect(try await recovered.quickCreationState().runs == [selected])
        #expect(await recovered.snapshot().assets.contains(where: { $0.id == unrelated.assetID }) == false)
        #expect(try await recovered.backupPlan().missing.isEmpty)
        #expect(quick.state.runs == [selected])
        #expect(await engine.requests.count == 1)
        try await recovered.close(); try await canvas.close(); try await store.close()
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
        let next = QuickGenerationController(store: reopened) { throw WorkflowIssue("No inference") }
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

    @Test(arguments: [false, true])
    func r52ImageTransferWhileChoosingInstallation(edit: Bool) async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let id = "image:" + (try ModelCatalog.flux2()).revision
        if edit {
            canvas.addNode(operationID: "d.image.generate")
            var node = try #require(canvas.selectedNode)
            node.parameters["modelID"] = .text("")
            try #require(quick.useSettings(node))
        }
        quick.selectCategory(.text)
        try await quick.flush()
        quick.selectCategory(.image)
        let prior = quick.state
        let generation = quick.modelSelectionGeneration
        let submit = try quick.prepareImageTransfer("**answer**", operationID: "d.image.generate", modelID: id)
        if edit {
            let original = try #require(quick.draft)
            quick.setParameter("promptText", value: .text("user edit"), draftID: original.id)
        }
        try await quick.flush()
        print("R52 picker edited=\(edit) revisionChanged=\(prior.revision != quick.state.revision) sameGeneration=\(generation == quick.modelSelectionGeneration) sameDrafts=\(prior.drafts == quick.state.drafts)")
        #expect(quick.state.revision != prior.revision)
        #expect(submit() == !edit)
        #expect(!submit())
        if !edit {
            #expect(quick.draft?.node.parameters["promptText"] == .text("**answer**"))
            #expect(quick.state.drafts.count == prior.drafts.count + 1)
        }
        #expect(await engine.requests.isEmpty)
        try await quick.flush()
        try await canvas.close(); try await store.close()
    }

    @Test func r52TransferSaveRetryDoesNotTransferTwice() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.selectCategory(.image)
        try await quick.flush()
        let original = quick.state.drafts
        let id = "image:" + (try ModelCatalog.flux2()).revision
        let commit = try quick.prepareImageTransfer("**answer**", operationID: "d.image.generate", modelID: id)
        let folder = store.rootURL
        let fm = FileManager.default
        let mode = try #require(try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)
        do {
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            defer { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path) }
            try #require(commit())
            await #expect(throws: (any Error).self) { try await quick.flush() }
            #expect(quick.saveIssue != nil && quick.lastImageTransfer?.savePending == true)
        }
        let draftID = try #require(quick.lastImageTransfer?.draftID)
        await quick.retrySave()
        #expect(quick.saveIssue == nil && quick.lastImageTransfer?.savePending == false)
        #expect(!commit())
        #expect(await engine.requests.isEmpty)
        try await canvas.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: folder)
        let saved = try await reopened.quickCreationState()
        #expect(saved.drafts.count == original.count + 1)
        for draft in original { #expect(saved.drafts.contains(draft)) }
        #expect(saved.drafts.first(where: { $0.id == draftID })?.node.parameters["promptText"] == .text("**answer**"))
        #expect(saved.runs.isEmpty)
        try await reopened.close()
    }

    @Test func r5PicturePickerCannotBindAnUnrelatedCanvasDraft() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        let modelID = "image:" + (try ModelCatalog.flux2()).revision
        let op = "d.image.generate"
        canvas.addNode(operationID: op)
        var node = try #require(canvas.selectedNode)
        node.parameters["modelID"] = .text("")
        node.parameters["promptText"] = .text("existing")
        try #require(quick.useSettings(node))
        let original = try #require(quick.draft)
        let abandoned = try quick.prepareImageTransfer("transfer", operationID: op, modelID: modelID)
        #expect(quick.draft == original)
        quick.setParameter("promptText", value: .text("edited"), draftID: original.id)
        #expect(!abandoned())
        let edited = try #require(quick.draft)
        let commit = try quick.prepareImageTransfer("transfer", operationID: op, modelID: modelID)
        #expect(commit())
        #expect(!commit())
        let added = try #require(quick.draft)
        #expect(added.id != edited.id && added.node.parameters["modelID"] == .text(modelID))
        #expect(edited.node.parameters["modelID"] == .text("") && added.node.parameters["promptText"] == .text("transfer"))
        try await quick.flush()
        #expect(await engine.requests.isEmpty)
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.quickCreationState()
        #expect(saved.drafts.contains(edited) && saved.drafts.contains(added))
        try await reopened.close()
    }

    @Test func transferredPromptProtectsOtherDraftsAndDoesNotSubmit() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        let empty = try #require(quick.draft)
        #expect(throws: WorkflowIssue.self) { try quick.transferImagePrompt(" ", to: empty) }
        let first = try quick.transferImagePrompt("A", to: empty)
        #expect(first.draftID == empty.id && !first.created && first.savePending)
        let original = try #require(quick.draft)
        #expect(throws: WorkflowIssue.self) { try quick.transferImagePrompt("stale", to: empty) }
        let receipt = try quick.transferImagePrompt("B", to: original)
        let copy = try #require(quick.draft)
        #expect(receipt.created && receipt.draftID != original.id && copy.id == receipt.draftID)
        #expect(copy.node.parameters["promptText"] == .text("B") && copy.inputs.isEmpty)
        try quick.resumeMediaDraft(original)
        #expect(quick.draft == original)
        try await quick.flush()
        #expect(await engine.requests.isEmpty)
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let recovered = try await reopened.quickCreationState()
        #expect(recovered.drafts.contains(copy) && recovered.drafts.contains(original))
        try await reopened.close()
    }

    @Test func fullDraftLedgerRejectsSelectionAndCanvasWithoutMutation() async throws {
        let (store, _, seed, canvas) = try await fixture()
        try await seed.flush()
        var ledger = seed.state
        let template = try #require(seed.draft)
        for _ in 1..<511 {
            var copy = template
            copy.id = UUID().uuidString
            copy.node.id = UUID()
            ledger.drafts.append(copy)
        }
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        let quick = QuickGenerationController(store: store) { canvas.services }
        await quick.load()
        quick.select(operationID: "d.model.language", modelID: "text:B")
        try await quick.flush()
        let before = quick.state
        try #require(before.drafts.count == 512)
        var over = before
        var extra = template
        extra.id = UUID().uuidString
        extra.node.id = UUID()
        over.drafts.append(extra)
        do {
            try await store.saveQuickCreationState(over, expectedRevision: before.revision)
            Issue.record("A 513th draft replaced a valid on-disk ledger")
        } catch {
            #expect(try await store.quickCreationState() == before)
        }
        quick.select(operationID: "d.model.language", modelID: "text:C")
        #expect(quick.state == before)
        var fromCanvas = template.node
        fromCanvas.parameters["modelID"] = .text("text:D")
        #expect(!quick.useSettings(fromCanvas))
        #expect(quick.state == before)
        try await quick.prepareForTermination()
        #expect(try await store.quickCreationState() == before)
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

    @Test func quickPublicationChecksEncodedBytesAtTheLimit() async throws {
        let (store, _, seed, canvas) = try await fixture()
        try await seed.flush()
        let draft = try #require(seed.draft)
        var ledger = seed.state
        ledger.runs = [QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: .failed,
                                     outputs: [:], candidates: [], issue: "")]
        let limit = 16 * 1_024 * 1_024
        let remaining = limit - (try ledger.checkedPublication().count)
        ledger.runs[0].issue = String(repeating: "a", count: remaining - 1)
        #expect(try ledger.checkedPublication().count == limit - 1)
        ledger.runs[0].issue?.append("a")
        #expect(try ledger.checkedPublication().count == limit)
        ledger.runs[0].issue?.append("a")
        #expect(throws: WorkflowIssue.self) { try ledger.checkedPublication() }
        try await canvas.close(); try await store.close()
    }

    @Test func fullQuickLedgerDoesNotStartOrCreatePhantomRuns() async throws {
        let (store, engine, seed, canvas) = try await fixture()
        try await seed.flush()
        let draft = try #require(seed.draft)
        var ledger = seed.state
        ledger.runs = (0..<ProjectStorageBudget.quickRuns).map { index in
            QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: index == 0 ? .failed : .completed,
                           outputs: [:], candidates: [], issue: "QA")
        }
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        let quick = QuickGenerationController(store: store) { throw WorkflowIssue("Unexpected submission") }
        await quick.load()
        let before = quick.state
        try #require(before.runs.count == ProjectStorageBudget.quickRuns)
        quick.start(); await quick.waitForCompletion()
        #expect(quick.state.runs.count == before.runs.count)
        #expect(quick.saveIssue == nil)
        quick.retryAttempt(before.runs[0].id); await quick.waitForCompletion()
        #expect(quick.state.runs.count == ProjectStorageBudget.quickRuns)
        #expect(await engine.requests.isEmpty)
        try await quick.prepareForTermination()
        try await canvas.close(); try await store.close()
    }

    @Test func quickSecondFailureDoesNotTransferReceipt() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let initial = try await store.loadQuickCreationStateForWriting()
        let rev = initial.state.revision
        var first = initial.state
        first.drafts[0].node.parameters["task"] = .text("published")
        let failed = WorkflowIssue("injected")
        await #expect(throws: failed) {
            _ = try await store.saveQuickCreationState(first, expectedRevision: rev,
                token: initial.token, afterPublication: { throw failed })
        }
        var second = first
        second.drafts[0].node.parameters["task"] = .text("never published")
        await #expect(throws: failed) {
            _ = try await store.saveQuickCreationState(second, expectedRevision: rev,
                token: initial.token, beforeWrite: { throw failed })
        }
        let late = try await store.loadQuickCreationStateForWriting()
        #expect(late.state.revision == rev + 1)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(second, expectedRevision: rev + 1, token: late.token)
        }
        let receipt = try await store.saveQuickCreationState(first, expectedRevision: rev, token: initial.token)
        #expect(receipt.revision == rev + 1)
        #expect(try await store.quickCreationState() == late.state)
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.quickCreationState() == late.state)
        try await reopened.close()
    }

    @Test func publishedQuickRetryIsNotInheritedByLoadedControllers() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let other = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
        await other.load()
        let before = quick.state
        var attempted = before
        attempted.drafts[0].node.parameters["task"] = .text("own pending publication")
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: before.revision,
                afterPublication: { throw WorkflowIssue("controlled publication failure") })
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
        let injected = WorkflowIssue("controlled token publication failure")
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
        let later = QuickGenerationController(store: store) { throw WorkflowIssue("No execution") }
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
                afterPublication: { throw WorkflowIssue("first publication failure") })
        }
        #expect(try await store.quickCreationState().revision == 1)
        _ = try await store.backupPlan()
        #expect(try await store.saveQuickCreationState(state, expectedRevision: 0) == 1)
        let current = try await store.quickCreationState()
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(current, expectedRevision: current.revision,
                afterPublication: { throw WorkflowIssue("another publication failure") })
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

    @Test(arguments: ["revision", "malformed", "unknown"])
    func controllerNeverReplacesChangedRevisionMalformedOrUnknownQuickBytes(change: String) async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        var external = quick.state
        external.textPresentation = .single
        if change == "revision" { external.revision += 1 }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(external)
        if change == "malformed" { bytes = Data("{not JSON".utf8) }
        if change == "unknown" {
            var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            object["unknownExtension"] = "preserve exactly"
            bytes = try JSONSerialization.data(withJSONObject: object)
        }
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        try bytes.write(to: file)
        let draft = quick.draft
        await #expect(throws: (any Error).self) { try await quick.flush() }
        #expect(quick.draft == draft && quick.saveIssue != nil)
        #expect(try Data(contentsOf: file) == bytes)
        if change == "revision" { _ = try await store.backupPlan() }
        else { await #expect(throws: (any Error).self) { _ = try await store.backupPlan() } }
        #expect(try Data(contentsOf: file) == bytes)
        try await canvas.close(); try await store.close()
    }

    @Test func publishedQuickStateFailureCanRetryWithoutAcceptingOtherWriters() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let before = quick.state
        var attempted = before; attempted.revision += 1
        attempted.drafts[0].node.parameters["task"] = .text("own publication")
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(attempted, expectedRevision: before.revision,
                afterPublication: { throw WorkflowIssue("controlled failure after atomic publication") })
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

        let restored = QuickGenerationController(store: store) { throw WorkflowIssue("unexpected inference") }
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
        let restored = QuickGenerationController(store: reopened) { throw WorkflowIssue("unexpected inference") }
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

    @Test(arguments: [QuickRunRecord.Status.running, .failed, .cancelled])
    func coldReopenRecoversPublishedAssetByFrozenRunAndAttemptWithoutExecuting(status: QuickRunRecord.Status) async throws {
        let (store, engine, quick, canvas) = try await fixture()
        try await quick.flush()
        var state = quick.state
        let runID = UUID(), attempt = WorkflowCandidate(seed: "42")
        let draft = try #require(quick.draft)
        state.runs.append(.init(id: runID, draft: draft, createdAt: Date(), status: status,
            outputs: [:], candidates: [attempt], issue: "原始失败", issueCode: "quick.failure.fieldNeedsInteger", issueArguments: ["field": "count"]))
        _ = try await store.saveQuickCreationState(state, expectedRevision: state.revision)
        let raw = try await store.publishWorkflowAsset(data: Data("published before crash".utf8), mediaType: "text/plain",
            name: "retained", operationID: draft.node.operationID, stepID: runID)
        let candidate = try await store.publishWorkflowAsset(data: Data("attempt retained".utf8), mediaType: "text/plain",
            name: "candidate", operationID: draft.node.operationID, stepID: attempt.attemptID)
        try await canvas.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = QuickGenerationController(store: reopened) { throw WorkflowIssue("reopen must never construct execution services") }
        await restored.load()
        #expect(restored.isLoaded)
        let recovered = try #require(restored.state.runs.last)
        #expect(recovered.status == (status == .running ? .interrupted : status))
        if status == .running { #expect(recovered.issueCode == "quick.failure.interrupted" && recovered.issueArguments == nil) }
        else { #expect(recovered.issueCode == "quick.failure.fieldNeedsInteger" && recovered.issueArguments == ["field": "count"]) }
        #expect(Set(recovered.outputs.values.compactMap(\.asset)) == Set([raw.record.reference, candidate.record.reference]))
        #expect(await engine.requests.isEmpty)
        try await restored.flush(); try await reopened.close()
    }

    @Test func independentAttemptsCaptureOneBatchAndNeverReassignToChangedDraft() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.setAttempts(3, draftID: try #require(quick.draft?.id))
        quick.start()
        quick.select(operationID: "d.model.language", modelID: "text:B")
        await quick.waitForCompletion()
        #expect(await engine.requests.count == 3)
        #expect(quick.state.runs.count == 3)
        #expect(Set(quick.state.runs.compactMap(\.batchID)).count == 1)
        #expect(quick.state.runs.compactMap(\.attemptIndex) == [1, 2, 3])
        #expect(quick.state.runs.allSatisfy { $0.draft.node.parameters["modelID"] == .text("text:A") && $0.status == .completed })
        #expect(quick.visibleRuns.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
    }

    @Test func crossProjectCopyPreservesOriginalAndStructuredParentsAndRejectsCollision() async throws {
        let (source, engine, quick, canvas) = try await fixture()
        let destination = try await ProjectStore.create(at: source.rootURL.deletingLastPathComponent().appendingPathComponent("另一项目.dproject"), name: "destination")
        let original = try await source.publishWorkflowAsset(data: Data("来源 👩🏽‍🎨".utf8), mediaType: "text/plain", name: "input", operationID: "d.asset.import")
        let notes = WorkflowNoteSequence(clock: .seconds, notes: [.init(id: "n", pitch: 60, start: 0, end: 0.2, velocity: 0.5)], duration: 0.2, sources: [original.record.reference])
        let data = try JSONEncoder().encode(notes.datum())
        let structured = try await source.publishWorkflowAsset(data: data, mediaType: WorkflowMediaFormat.noteType, name: "notes", parents: [original.record.reference], operationID: "d.music.notes")
        let snapshot = await source.snapshot()
        let copied = try await destination.copyWorkflowAsset(structured.record.reference, from: source)
        let decoded = try WorkflowNoteSequence(datum: JSONDecoder().decode(WorkflowDatum.self, from: await destination.workflowData(copied)))
        #expect(decoded.notes == notes.notes)
        let destinationID = await destination.snapshot().id
        #expect(decoded.sources.count == 1 && decoded.sources[0].projectID == destinationID)
        #expect(try await destination.workflowData(decoded.sources[0]) == Data("来源 👩🏽‍🎨".utf8))
        #expect(try await destination.copyWorkflowAsset(structured.record.reference, from: source) == copied)
        #expect(await source.snapshot() == snapshot)
        #expect(try await source.workflowData(structured.record.reference) == data)
        let other = try await ProjectStore.create(at: source.rootURL.deletingLastPathComponent().appendingPathComponent("碰撞.dproject"), name: "collision")
        let collision = try await other.publishWorkflowAsset(data: Data("来源 👩🏽‍🎨".utf8), mediaType: "text/plain", name: "input", operationID: "d.asset.import", assetID: original.asset.id)
        await #expect(throws: (any Error).self) { try await destination.copyWorkflowAsset(collision.record.reference, from: other) }
        #expect(await engine.requests.isEmpty)
        try await other.close(); try await destination.close(); try await quick.flush(); try await canvas.close(); try await source.close()
    }

    @Test func sharedRuntimeResultCopyRejectsWrongOwnerAndChangedFiles() async throws {
        try await withFixture { fixture in
            let owner = try await ProjectStore.create(at: fixture.project, name: "runtime owner")
            let destination = try await ProjectStore.create(at: fixture.directory.appendingPathComponent("destination.dproject"), name: "project")
            let request = fixture.request()
            _ = try await destination.enqueue(request: request)
            let output = try fixture.publishPNG(jobID: request.id)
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


extension QuickGenerationTests {
    @Test func parameterPromptsRemainValidAndConditionalSourceCannotDisappear() async throws {
        let (store, _, _, canvas) = try await fixture()
        let quick = QuickGenerationController(store: store) { throw WorkflowIssue("No inference") }
        await quick.load()
        for operation in [WorkflowModelRoutes.qwen35, "d.image.generate", "d.video.generate", WorkflowModelRoutes.ace] {
            quick.select(operationID: operation, modelID: "fixture")
            #expect(quick.draft?.node.operationID == operation)
            quick.setParameter(operation == WorkflowModelRoutes.qwen35 ? "task" : "promptText", value: .text("Controlled prompt"), draftID: try #require(quick.draft?.id))
            #expect(quick.inputIssue == nil)
        }
        let draft = try #require(quick.draft)
        quick.setParameter("mode", value: .text("cover"), draftID: draft.id)
        #expect(quick.inputIssue != nil && !quick.canStart)
        quick.setParameter("mode", value: .text("generate"), draftID: draft.id)
        #expect(quick.inputIssue == nil)
        try await quick.prepareForTermination(); try await canvas.close(); try await store.close()
    }
}

extension QuickGenerationTests {
    @Test func failureMetadataRoundTripAndLegacyRecordRemainReadable() throws {
        let definition = try #require(WorkflowRegistry.standard.operation("d.model.language")?.definition)
        let draft = QuickDraft(id: "owned", node: definition.makeNode())
        var run = QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: .failed, outputs: [:], candidates: [], issue: nil)
        run.retainFailure(WorkflowIssue("raw诊断", code: "quick.failure.fieldNeedsInteger", arguments: ["field": "count"]))
        let bytes = try JSONEncoder().encode(run)
        #expect(try JSONDecoder().decode(QuickRunRecord.self, from: bytes) == run)
        var legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "issueCode"); legacy.removeValue(forKey: "issueArguments")
        let restored = try JSONDecoder().decode(QuickRunRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(restored.id == run.id && restored.issue == "raw诊断" && restored.issueCode == nil)
        run.issue = "another raw failure"
        #expect(run.issueCode == nil && run.issueArguments == nil)
    }
}
