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

actor QuickFixtureEngine: InferenceEngine {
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

    func fixture(quickSelection: (@MainActor (String, String?) -> WorkflowModelResolution)? = nil)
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
                throw DIssue("No inference")
            }
        }
        let canvas = WorkflowController(services: services()); await canvas.load()
        await quick.load(); quick.select(operationID: "d.model.language", modelID: "text:A")
        let id = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text("重写这段话"), draftID: id)
        return (store, engine, quick, canvas)
    }

    func imageData() throws -> Data {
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

    @Test func invalidOrderedInputIsVisibleAndOnlyExplicitSnapshotClearAllowsImport() async throws {
        let (store, engine, quick, canvas) = try await fixture()
        quick.select(operationID: WorkflowModelRoutes.fluxDev, modelID: "image:dev")
        quick.setParameter("promptText", value: .text("Controlled input test"), draftID: try #require(quick.draft?.id))
        let draftID = try #require(quick.draft?.id)
        let port = try #require(quick.definition?.inputs.first(where: { $0.assetListKind == .image }))
        let image = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
            metadata: .init(width: 2, height: 2), name: "retained image", operationID: "d.asset.import").record.reference
        let invalid: [(WorkflowValue, String, String)] = [
            (.data(.list(element: .asset(.image), items: [])), "quick.failure.orderedAssetListEmpty", "列表为空"),
            (.data(.text("wrong type")), "quick.failure.savedInputAssetStructureInvalid", "不是有序资产列表"),
            (.data(.list(element: .asset(.image), items: [
                .init(id: "duplicate", value: .asset(image)), .init(id: "duplicate", value: .asset(image))])), "quick.failure.orderedAssetListDuplicateIdentity", "资产列表里有重复的项目")
        ]
        for (value, code, reason) in invalid {
            quick.setInput(port.id, value: value, draftID: draftID)
            let captured = try #require(quick.draft)
            #expect(quick.inputIssueCode == "quick.failure.portInput")
            #expect(quick.inputIssueArguments["port"] == port.id)
            #expect(quick.inputIssueArguments["causeCode"] == code)
            let issue = try #require(quick.inputIssue)
            #expect(issue.contains(reason))
            #expect(!quick.canStart)
            #expect(throws: DIssue.self) { try quick.inputAssetItems(port: port, draftID: draftID) }
            #expect(throws: DIssue.self) {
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
    struct StoredCollections: Decodable {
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

    @Test func closingEmptyQuickDoesNotCreateAFileOrAdoptTheFirstWriter() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("NoEdits-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: folder.appendingPathComponent("New.dproject"), name: "New")
        let first = QuickGenerationController(store: store) { throw DIssue("No execution") }
        let stale = QuickGenerationController(store: store) { throw DIssue("No execution") }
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
        #expect(throws: DIssue.self) { try ledger.checkedPublication() }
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
        let quick = QuickGenerationController(store: store) { throw DIssue("Unexpected submission") }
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

}
