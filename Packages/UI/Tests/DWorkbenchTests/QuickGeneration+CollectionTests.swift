import DInference
import CryptoKit
import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

extension QuickGenerationTests {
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
        #expect(throws: DIssue.self) {
            try QuickProjectDraftTransfer.image(unknown, capability: .scalableKlein4B,
                modelID: "image:fixture", title: "Original", reference: nil)
        }
        #expect(saved.imageSettings.executionProfile == ImageExecutionCapability.verified512.profile)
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
        let result = QuickGenerationController(store: reopened) { throw DIssue("No inference") }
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
            #expect(DIssue.presentation(for: error)?.code == "project.failure.alreadyExists")
        }
        #expect(try Data(contentsOf: target) == collided)
        #expect(try target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == before.contentModificationDate)
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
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
        #expect(throws: DIssue.self) {
            try quick.commitImportedAssets([image, text], port: port, draftID: captured.id,
                                           expectedNode: captured.node, expectedInputs: captured.inputs)
        }
        #expect(quick.draft?.inputs[port.id] == nil)
        quick.setInput(port.id, value: .asset(image), draftID: captured.id)
        #expect(throws: DIssue.self) {
            try quick.commitImportedAssets([image], port: port, draftID: captured.id,
                                           expectedNode: captured.node, expectedInputs: captured.inputs)
        }
        #expect(quick.draft?.inputs[port.id] == .asset(image))
        quick.select(operationID: "d.model.language", modelID: "text:other")
        let other = quick.draft
        #expect(throws: DIssue.self) {
            try quick.commitImportedAssets([image], port: port, draftID: captured.id,
                                           expectedNode: captured.node, expectedInputs: [port.id: .asset(image)])
        }
        #expect(quick.draft == other)
        #expect(await store.snapshot().assets.contains(where: { $0.id == image.assetID }))
        #expect(await store.snapshot().assets.contains(where: { $0.id == text.assetID }))
        #expect(await engine.requests.isEmpty)
        try await quick.flush(); try await canvas.close(); try await store.close()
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
            throw DIssue("Unexpected inference")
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

    @Test func declaredImagePromptUsesItsActualPortAndLeavesHistoryAlone() throws {
        let legacy = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.fluxDev)?.definition)
        #expect(legacy.quickPromptFieldID == "promptText")
        #expect(legacy.acceptsPromptAlone)
        var needsInput = legacy
        needsInput.inputs.append(.init("requiredSource", "source", kinds: [.image], required: true))
        #expect(!needsInput.acceptsPromptAlone)
        let routes = DeclaredModel.routes.filter { $0.task == .image && $0.schema.inputs["prompt"] != nil }
        // A reduced checkout can remove an engine. Every installed declaration
        // outside the frozen catalog must still have its offered prompt route.
        let frozen = Set(try FrozenModelCatalog.entries().map(\.id))
        for model in try DeclaredModel.catalog.get().models
        where model.offered && model.commandOnly != true && !frozen.contains(model.id) {
            for task in model.tasks where task.task == .image && task.inputs["prompt"] != nil {
                #expect(routes.contains { $0.model.id == model.id && $0.schema == task })
            }
        }
        for route in routes {
            var definition = try route.operation().definition
            let field = try #require(definition.quickPromptFieldID)
            #expect(field == "prompt")
            var node = definition.makeNode()
            node.parameters[field] = .text("A blue bicycle")
            #expect(node.parameters["promptText"] == nil && node.parameters["count"] == nil)
            let draft = QuickDraft(id: UUID().uuidString, node: node)
            let saved = try JSONEncoder().encode(draft)
            let copy = try JSONDecoder().decode(QuickDraft.self, from: saved)
            #expect(copy == draft && copy.promptSummary == "A blue bicycle")
            definition.inputs.removeAll { $0.id == field }
            #expect(definition.quickPromptFieldID == nil)
            let allowed = WorkflowModelRoutes.permitsSelection(operationID: route.id, modelID: route.identity)
            #expect(allowed == route.model.offered)
        }
    }

    @Test func transferredPromptProtectsOtherDraftsAndDoesNotSubmit() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        let empty = try #require(quick.draft)
        #expect(throws: DIssue.self) { try quick.transferImagePrompt(" ", to: empty) }
        let first = try quick.transferImagePrompt("A", to: empty)
        #expect(first.draftID == empty.id && !first.created && first.savePending)
        let original = try #require(quick.draft)
        #expect(throws: DIssue.self) { try quick.transferImagePrompt("stale", to: empty) }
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

    @Test func quickSecondFailureDoesNotTransferReceipt() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let initial = try await store.loadQuickCreationStateForWriting()
        let rev = initial.state.revision
        var first = initial.state
        first.drafts[0].node.parameters["task"] = .text("published")
        let failed = DIssue("injected")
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
        let restored = QuickGenerationController(store: reopened) { throw DIssue("reopen must never construct execution services") }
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
}
