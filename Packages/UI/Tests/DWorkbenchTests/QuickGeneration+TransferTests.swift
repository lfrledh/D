import DInference
import CryptoKit
import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

extension QuickGenerationTests {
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

    @Test func clearOrderedInputRejectsChangedDraftNodeAndInputSnapshot() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:vlm")
        let captured = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first(where: { $0.assetListKind == .image }))
        quick.setInput(port.id, value: .data(.list(element: .asset(.image), items: [])), draftID: captured.id)
        let invalid = try #require(quick.draft)
        quick.setParameter("task", value: .text("changed"), draftID: captured.id)
        #expect(throws: DIssue.self) {
            try quick.clearInputAssetList(port: port, draftID: captured.id,
                                          expectedNode: invalid.node, expectedInputs: invalid.inputs)
        }
        #expect(quick.draft?.inputs[port.id] == invalid.inputs[port.id])
        let changedNode = try #require(quick.draft)
        quick.setInput("content", value: .data(.text("changed content")), draftID: captured.id)
        #expect(throws: DIssue.self) {
            try quick.clearInputAssetList(port: port, draftID: captured.id,
                                          expectedNode: changedNode.node, expectedInputs: changedNode.inputs)
        }
        quick.select(operationID: "d.model.language", modelID: "text:other")
        #expect(throws: DIssue.self) {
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

    @Test func unknownStateAndSameRevisionExternalEditNeverOverwritten() async throws {
        let (store, _, quick, canvas) = try await fixture()
        try await quick.flush()
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let original = try Data(contentsOf: file)
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["futureMeaning"] = "must survive"
        let unknown = try JSONSerialization.data(withJSONObject: object)
        try unknown.write(to: file)
        let readOnly = QuickGenerationController(store: store, makeServices: { throw DIssue("must not run") })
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
        let newest = QuickGenerationController(store: store) { throw DIssue("No execution") }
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

    @Test func twentyUneditedQuickClosuresDoNotWriteOrAdoptAnotherOwnersRevision() async throws {
        let (store, _, first, canvas) = try await fixture()
        try await first.flush()
        let file = store.rootURL.appendingPathComponent("quick-creation.json")
        let bytes = try Data(contentsOf: file)
        let identity = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        for _ in 0..<20 {
            let other = QuickGenerationController(store: store) { throw DIssue("No execution") }
            await other.load()
            try #require(other.isLoaded)
            try await other.prepareForTermination()
        }
        #expect(try Data(contentsOf: file) == bytes)
        let finalIdentity = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        #expect(try #require(identity).isEqual(finalIdentity))
        let next = QuickGenerationController(store: store) { throw DIssue("No execution") }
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

    @Test func parameterPromptsRemainValidAndConditionalSourceCannotDisappear() async throws {
        let (store, _, _, canvas) = try await fixture()
        let quick = QuickGenerationController(store: store) { throw DIssue("No inference") }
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
