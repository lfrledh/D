import DTestSupport
import AppKit
import DInference
@testable import DWorkbench
import Foundation
import Observation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import UI

extension WorkflowWorkspacePresentationTests {
    @Test func imageComparisonKeepsModelIdentityEvenWithSameRevision() throws {
        let spec = try #require(DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" })
        let request = ImageRequest(prompt: "test", width: 512, height: 512, steps: 4, guidanceScale: 1, seed: 9)
        let directory = FileManager.default.temporaryDirectory
        let call = try spec.imageInvocation(request, resolved: ImageExecutionCapability.verified512.profile, directory: directory)
        let location = ModelReference(directory: directory, revision: spec.executionRevision)
        var encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(call)) as? [String: Any])
        encoded["modelID"] = "fixture-second-engine"
        let other = try JSONDecoder().decode(EngineInvocation.self, from: JSONSerialization.data(withJSONObject: encoded))
        let a = RecordedImageOptions(.init(model: location, input: .declared(call)))
        let b = RecordedImageOptions(.init(model: location, input: .declared(other)))
        #expect(a.values["model"] == call.modelID)
        #expect(a.differences(from: b) == ["model"])
    }

    @Test func passageReconcileOnlyKeepsExactOwnerAndRejectsReplay() async throws {
        let f = try await RenderingWorkspaceFixture.make(textBackendID: "fixture.text")
        let source = try TextDraftDocument(text: "前🙂后🙂")
        let selection = try TextRewriteSelection(document: source, range: NSRange(location: 1, length: 2))
        #expect(throws: TextDraftError.self) {
            _ = try selection.replacing(in: TextDraftDocument(text: source.text), with: "no")
        }
        let v = f.viewer(.init(title: "v", subtitle: "", value: .data(.text(source.text))))
        await v.load()?.value
        let g = v.generation, epoch = f.owner.navigationEpoch
        let before = await f.store.snapshot()
        v.pendingPassage = g
        let another = WorkflowViewerTarget(title: "other", subtitle: "", value: .data(.text("other")))
        v.replace(another)
        #expect(!v.mayReplace && v.generation == g && v.target.title == "v")
        #expect(v.load() == nil)
        v.pendingPassage = nil
        #expect(v.mayReplace)
        v.savingPassage = g
        var observed = false
        let editor = try await f.owner.createRewrittenDocument(name: "Copy", source: source,
            selection: selection, replacement: "新", expected: f.store, epoch: epoch, current: {
                if !v.canRead { observed = true; v.reconcile() }
                return v.generation == g && !v.suspended && v.ownerIsCurrent
            })
        v.savingPassage = nil
        #expect(observed && v.canRead && v.generation == g)
        #expect(editor.editor.document.text == "前新后🙂" && editor.canUndo)
        await #expect(throws: DIssue.self) {
            _ = try await f.owner.createRewrittenDocument(name: "Stale", source: source,
                selection: selection, replacement: "错", expected: f.store, epoch: epoch, current: { true })
        }
        editor.undo()
        try await editor.flush()
        let after = await f.store.snapshot()
        #expect(after.documents.count == before.documents.count + 1)
        #expect(after.documents.first { $0.id == editor.editor.document.id }?.textDraft?.text == source.text)
        #expect(await f.engine.submissions == 0)
        v.stop()
        try await f.close()
    }


    @Test(arguments: [false, true]) func retainedNativeHostsForwardMetadataCloseGateWithoutReplacingEditor(preserveSize: Bool) async throws {
        let state = MetadataHostProbeState()
        let lifecycle = MetadataEditorLifecycle(begin: { state.gateHits += 1 })
        func view(_ visible: Bool) -> some View {
            RetainedContentHost(content:
                RetainedContentHost(content: MetadataHostProbe(state: state), visible: true, identifier: "inner"),
                visible: visible, identifier: "outer", preservesHiddenSize: preserveSize)
                .environment(\.metadataEditorLifecycle, lifecycle)
        }
        let host = NSHostingView(rootView: view(true)); host.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        try await host.waitForTestLayout()
        #expect(state.starts == 1 && state.gateHits > 0)
        let gates = state.gateHits
        host.rootView = view(false); host.layoutSubtreeIfNeeded()
        try await host.waitForTestLayout()
        host.rootView = view(true); host.frame.size.width = 340
        try await host.waitForTestLayout()
        #expect(state.starts == 1 && state.gateHits >= gates && state.updates > 0)
    }

    @Test func metadataLateReadDoesNotReplaceNewObjectAndSameObjectRefreshRetainsDraftParent() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("metadata-identity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Test.dproject"), name: "Metadata")
        let runtime = WorkbenchSession(engine: WorkspaceNoInference(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: .init(store: store, session: runtime,
            resolveText: { throw DIssue("No model") }, resolveImage: { throw DIssue("No model") }))
        await controller.load()
        let a = try await store.publishWorkflowAsset(data: Data("A".utf8), mediaType: "text/plain", name: "A", operationID: "d.text.input")
        let b = try await store.publishWorkflowAsset(data: Data("B".utf8), mediaType: "text/plain", name: "B", operationID: "d.text.input")
        let first = try await store.assetMetadataSnapshot(id: a.asset.id), second = try await store.assetMetadataSnapshot(id: b.asset.id)
        let aid = WorkflowAssetPreviewState.Identity(controller: controller, reference: a.record.reference)
        let bid = WorkflowAssetPreviewState.Identity(controller: controller, reference: b.record.reference)
        let state = AssetMetadataLoadState()
        var pending: CheckedContinuation<ProjectAssetMetadataSnapshot, Error>?
        let slow = Task { @MainActor in await state.load(identity: aid) { try await withCheckedThrowingContinuation { pending = $0 } } }
        await Task.yield()
        let callback = try #require(pending)
        await state.load(identity: bid) { second }
        callback.resume(returning: first); await slow.value
        #expect(state.snapshot?.asset.id == b.asset.id && state.identity == bid)
        pending = nil
        let refresh = Task { @MainActor in await state.load(identity: bid) { try await withCheckedThrowingContinuation { pending = $0 } } }
        await Task.yield()
        let refreshCallback = try #require(pending)
        #expect(state.snapshot?.asset.id == b.asset.id) // Keep the editor's presentation parent during a refresh.
        state.invalidate(); refreshCallback.resume(returning: second); await refresh.value
        #expect(state.snapshot == nil && state.identity == nil)
        let results = WorkflowResultQueryState(), tags = try SharedLibraryStore()
        var waiting: CheckedContinuation<[ProjectAssetMetadataSnapshot], Error>?
        let oldRead = Task { @MainActor in await results.load(identity: .init(controller: controller, references: [a.record.reference])) {
            try await withCheckedThrowingContinuation { waiting = $0 }
        } }
        await Task.yield(); let oldCallback = try #require(waiting)
        await results.load(identity: .init(controller: controller, references: [b.record.reference])) { [second] }
        oldCallback.resume(returning: [first]); await oldRead.value
        #expect(Set(results.items.keys) == [b.record.reference] && !results.isLoading)
        results.query = .init(properties: .init(width: .init(minimum: 9999)))
        #expect(!results.keepsVisible(.asset(b.record.reference), store: tags))
        let failure = WorkflowCandidate(error: "failed before publication", seed: "none")
        #expect(results.keepsVisible(.collection([failure]), store: tags))
        #expect(results.keepsVisible(.data(.text("waiting for a decision")), store: tags))
        await results.load(identity: .init(controller: controller, references: [b.record.reference])) { throw DIssue("Read unavailable", code: "project.failure.systemError", arguments: ["systemCode": "28"]) }
        #expect(results.failure?.reason.contains("Read unavailable") == true && !results.isLoading)
        #expect(results.failure?.code == "project.failure.systemError" && results.failure?.arguments?["systemCode"] == "28")
        let before = await store.snapshot()
        let expected = ProjectAssetEditBaseline(project: before, asset: b.asset)
        try await controller.saveAssetAnnotations(expected: expected, name: nil, note: "Saved by current controller", isFavorite: nil)
        await #expect(throws: DIssue.self) { try await controller.saveAssetAnnotations(expected: expected, name: nil, note: "Stale draft", isFavorite: nil) }
        controller.deactivateAfterClose()
        await #expect(throws: DIssue.self) { try await controller.saveAssetAnnotations(expected: expected, name: "Closed writer", note: nil, isFavorite: nil) }
        let saved = try await store.assetMetadataSnapshot(id: b.asset.id)
        #expect(saved.asset.name == b.asset.name && saved.asset.note == "Saved by current controller")
        try await store.close()
    }

    @Test func explicitPanelIntentPreservesResourcesPinAndRunTarget() {
        let a = UUID(), b = UUID(), run = UUID()
        var state = WorkflowWorkspacePanels()
        state.selectPreparation(.programs)
        state.selectRun(run)
        state.selectResult(node:a,call:nil)
        state.inspect(a)
        #expect(state.preparation == .configuration && state.output == .node)
        state.pinned = true
        state.inspect(b)
        #expect(state.nodeID == a && state.runID == run)
        state.clearSelection()
        #expect(state.preparation == .programs && state.output == .node && state.nodeID == a)
        state.pinned = false; state.clearSelection()
        #expect(state.output == .node && state.nodeID == a && state.runID == run)
        state.selectPreparation(.models)
        #expect(state.lastResource == .models && state.runID == run)
    }

    @Test func resultTagDraftCannotWriteAfterItsControllerCloses() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("tag-owner-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Test.dproject"), name: "Test")
        let published = try await store.publishWorkflowAsset(data: Data("text".utf8), mediaType: "text/plain", name: "source", operationID: "d.text.input")
        let runtime = WorkbenchSession(engine: WorkspaceNoInference(), backendID: "never", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No model") }, resolveImage: { throw DIssue("No model") }))
        await controller.load()
        let check = WorkflowMetadataTarget.validation(controller: controller, assetID: published.asset.id)
        try check()
        controller.deactivateAfterClose()
        #expect(throws: DIssue.self) { try check() }
        try await store.close()
    }

    @Test(arguments: [false, true])
    func finiteReviewDeletedResultTagStaysVisibleAndRemovable(any: Bool) throws {
        let store = try SharedLibraryStore()
        let tag = try #require(store.createTags(["temporary"]).first)
        let reference = WorkflowAssetReference(projectID: UUID(), assetID: UUID(), version: UUID(), kind: .image, sha256: String(repeating: "a", count: 64))
        let key = "asset:" + reference.projectID.uuidString + ":" + reference.assetID.uuidString
        try store.addTags([tag], to: [key])
        let state = WorkflowResultQueryState()
        let path: WritableKeyPath<SharedLibraryQuery, Set<UUID>> = any ? \.anyTagIDs : \.allTagIDs
        state.query[keyPath: path] = [tag]
        state.query.contentKinds = [.image]
        #expect(state.matches(reference, store: store))
        try store.deleteTags([tag]) // Legal: this is a result draft, not a saved query.
        #expect(!state.matches(reference, store: store))
        #expect(throws: SharedLibraryError.self) { try store.createSavedQuery(name: "invalid", query: state.query) }
        let chips = WorkflowResultQueryState.tagConditions(state.query[keyPath: path], store: store, missingLabel: "Deleted tag")
        #expect(chips.count == 1 && chips[0].id == tag)
        #expect(chips[0].title == "Deleted tag")
        #expect(!chips[0].title.contains(tag.uuidString))
        try store.undo()
        #expect(state.matches(reference, store: store))
        #expect(WorkflowResultQueryState.tagConditions(state.query[keyPath: path], store: store, missingLabel: "Deleted tag").first?.title == "temporary")
        try store.redo()
        state.query[keyPath: path].remove(chips[0].id) // Same mutation as the real chip button.
        #expect(state.matches(reference, store: store))
        #expect(state.query.contentKinds == [.image] && state.query[keyPath: path].isEmpty)
        #expect(store.metadata.tags[tag] == nil && store.canUndo)
    }

    @Test(arguments: [false, true])
    func viewerAdmissionRejectsActualUnavailableOwnerOrClosedSource(registeredOwner: Bool) async throws {
        let f = try await RenderingWorkspaceFixture.make()
        let model = WorkbenchModel(projectSession: f.owner)
        let coordinator = WorkflowViewerCoordinator()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: window.contentLayoutRect)
        defer { window.close() }
        if registeredOwner {
            WorkbenchChildPanels.registerOwner(window)
            _ = await f.owner.requestClose()
            #expect(!f.owner.canEditLibraryMetadata && f.owner.currentStore == nil)
        } else {
            #expect(!WorkbenchChildPanels.isOwner(window) && f.owner.canEditLibraryMetadata)
        }
        let expected = registeredOwner ? "workflow.viewer.sourceUnavailable" : "workflow.viewer.ownerUnavailable"
        let target = WorkflowViewerTarget(title: "Frozen original", subtitle: "", value: .data(.text("unchanged")))
        do {
            try coordinator.open(target, model: model, language: nil, ownerWindow: window)
            Issue.record("Unavailable viewer admission unexpectedly succeeded")
        } catch let issue as DIssue {
            #expect(issue.code == expected)
        }
        #expect(coordinator.count == 0)
        #expect(await f.engine.submissions == 0)
        #expect(f.owner.errorMessage == nil)
        try await f.close()
    }

    @Test func viewerCommandFailureStaysWithVisibleViewerAndKeepsContent() async throws {
        let f = try await RenderingWorkspaceFixture.make()
        let viewer = f.viewer(.init(title: "Original", subtitle: "", value: .data(.text("frozen output"))))
        await viewer.load()?.value
        let generation = viewer.generation, language = UILanguageStore(preferredLanguages: ["en"])
        viewer.performViewerCommand { throw DIssue("exact original diagnostic", code: "workflow.viewer.windowLimit") }
        let issue = try #require(viewer.commandIssue)
        #expect(issue.code == "workflow.viewer.windowLimit" && issue.reason == "exact original diagnostic")
        #expect(viewer.displayedValue == .data(.text("frozen output")) && viewer.generation == generation && viewer.failure == nil)
        #expect(f.owner.errorMessage == nil)
        #expect(workflowText(language, issue.code!) == "The viewer limit (4 windows) has been reached. Close one before opening another.")
        try language.select("zh-Hans")
        #expect(workflowText(language, issue.code!) == "查看窗口已达到上限（4 个）。请先关闭一个，再打开新窗口。")
        viewer.performViewerCommand {}
        #expect(viewer.commandIssue == nil && viewer.generation == generation)
        viewer.suspend(); try await f.close()
    }

    @Test(arguments: ["zh-Hans", "en"])
    func modelDraftInsertionAndPreparationCopyInBothLanguages(locale: String) async throws {
        let f = try await RenderingWorkspaceFixture.make()
        let language = UILanguageStore(settings: f.settings, preferredLanguages: [locale])
        try language.select(locale)
        let entry = try #require(SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: language)
            .first { entry in
                guard case .operation(let id, _) = entry.selection else { return false }
                return f.controller.registry.operation(id)?.definition.modelKind == .text
            })
        #expect(SharedLibraryBrowserLogic.insertionIssue(for: entry, controller: f.controller, language: language) == nil)
        #expect(language.text("workflow.node.prepare.notReady", fallback: "missing").contains(locale == "en" ? "not ready" : "未就绪"))
        #expect(language.text("workflow.node.prepare.download", fallback: "missing") == (locale == "en" ? "Download Model" : "下载模型"))
        // Approved wording in D-UI-TEXT-04-rewrite.tsv, line 458.
        let mismatch = locale == "en"
            ? "This model can’t be used with this node. Nothing was changed."
            : "这个模型不能用于此节点。未做任何更改。"
        #expect(workflowText(language, "workflow.node.prepare.identityMismatch") == mismatch)
        try await f.close()
    }

    @Test(arguments: [false, true])
    func assetDragRetainsIndependentDestinationWhileCanvasIsClosed(explicitInstance: Bool) async throws {
        let f = try await RenderingWorkspaceFixture.make()
        f.controller.deactivateAfterClose()
        let project = UUID(), instance = UUID(), asset = UUID()
        let selection: SharedLibraryBrowserSelection = explicitInstance
            ? .assetInstance(projectID: project, instanceID: instance, assetID: asset)
            : .asset(projectID: project, assetID: asset)
        let entry = SharedLibraryBrowserEntry(item: .init(key: "asset-test", title: "Fixture", kind: .asset, readiness: .available), selection: selection)
        #expect(SharedLibraryBrowserLogic.insertionIssue(for: entry, controller: f.controller, language: nil) != nil)
        let provider = SharedLibraryBrowserLogic.dragProvider(for: entry, controller: f.controller)
        let value: WorkflowCanvasTransfer = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: WorkflowCanvasTransfer.self) { continuation.resume(with: $0) }
        }
        #expect(value == (explicitInstance ? .assetInstance(projectID: project, instanceID: instance, assetID: asset) : .asset(projectID: project, assetID: asset)))
        try await f.close()
    }

    @Test(arguments: [false, true])
    func actualQuickLibraryDragKeepsLegacyAssetWhileCanvasHasOwner(explicitInstance: Bool) async throws {
        let f = try await RenderingWorkspaceFixture.make()
        #expect(f.controller.assetLibraryOwner != nil)
        let project = UUID(), instance = UUID(), asset = UUID()
        let selection: SharedLibraryBrowserSelection = explicitInstance
            ? .assetInstance(projectID: project, instanceID: instance, assetID: asset)
            : .asset(projectID: project, assetID: asset)
        let entry = SharedLibraryBrowserEntry(item: .init(key: "other-project-asset", title: "Fixture", kind: .asset, readiness: .available), selection: selection)
        let metadata = try SharedLibraryStore(fileURL: f.root.appendingPathComponent("library.json"))
        // Quick/Chat share the live canvas controller for Add-to-Canvas, but do
        // not own its asset collection. Exercise the real view provider branch.
        let browser = SharedLibraryBrowser(entries: [entry], store: metadata,
            onUse: { _ in }, onAdd: { _ in }, onPreview: { _ in }, onPrepare: { _ in },
            onImport: {}, onClose: {})
        let provider = browser.dragProvider(for: entry.id, using: f.controller)
        #expect(provider.hasItemConformingToTypeIdentifier("org.d-workbench.canvas-item"))
        let value: WorkflowCanvasTransfer = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: WorkflowCanvasTransfer.self) { continuation.resume(with: $0) }
        }
        #expect(value == (explicitInstance ? .assetInstance(projectID: project, instanceID: instance, assetID: asset) : .asset(projectID: project, assetID: asset)))
        #expect(f.controller.runs.isEmpty)
        try await f.close()
    }

    @Test func actualProjectLibraryDragKeepsExactRuntimeCollectionPayload() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let graph = try f.runtimeValueGraph()
        await c.run(target: graph.nodes[0].id, only: false)
        let value = try #require(WorkflowLibraryValue.entries(c, language: nil).compactMap(\.runtimeValue).first)
        let source = WorkflowLibrarySource.runtime(try WorkflowRuntimeAssetSource(call: value.call, port: value.port, value: value.value))
        let owner = try #require(c.assetLibraryOwner)
        try await c.setCollected([source], collected: true, owner: owner)
        let entry = try #require(WorkflowLibraryValue.collectedEntries(c, language: nil, library: nil).first)
        let metadata = try SharedLibraryStore(fileURL: f.root.appendingPathComponent("library.json"))
        let browser = SharedLibraryBrowser(entries: [entry], store: metadata, onCollect: { _, _ in },
            onUse: { _ in }, onAdd: { _ in }, onPreview: { _ in }, onPrepare: { _ in },
            onImport: {}, onClose: {})
        let provider = browser.dragProvider(for: entry.id, using: c)
        #expect(provider.registeredTypeIdentifiers == [UTType.workflowCanvasItem.identifier])
        #expect(provider.suggestedName == nil, "Async collection captures are internal data, never promised files")
        let payload: WorkflowCanvasTransfer = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: WorkflowCanvasTransfer.self) { continuation.resume(with: $0) }
        }
        #expect(payload == .libraryItems(owner: owner, items: [.source(source)]))
        #expect((await f.engine.submissions) == 0)
        try await f.close()
    }

    @Test(arguments: ["program", "registered-ready", "registered-unprepared", "unregistered", "wrong-kind", "removed", "changed-target", "read-only", "closed"])
    func libraryProviderThroughProductionCanvasCommandRespectsExactAdmission(scenario: String) async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addExample("template")
        let graph = try #require(c.graph)
        let scope = WorkflowCanvasScope(rootGraphID: graph.id, rootRevision: graph.revision,
            graphID: graph.id, bodyPath: [], projectID: c.projectID, instanceID: c.projectInstanceID)
        let catalog = try #require(SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil)
            .first { entry in
                guard case .operation(let id, _) = entry.selection else { return false }
                return c.registry.operation(id)?.definition.modelKind == .text
            })
        guard case .operation(let operation, let model) = catalog.selection else { throw DIssue("Missing catalog model") }
        let modelID = try #require(model)
        let program = SharedLibraryBrowserEntry(item: .init(key: "operation:d.text.input", title: "Text input", kind: .program, readiness: .available),
            selection: .operation(id: "d.text.input", modelID: nil))
        let isProgram = ["program", "changed-target", "read-only", "closed"].contains(scenario)
        if !isProgram && scenario != "unregistered" {
            c.modelChoices = [.init(id: modelID, kind: scenario == "wrong-kind" ? .image : .text, displayName: "Fixture registered model")]
        }
        let entry = isProgram ? program : try #require(SharedLibraryProjection.entries(models: c.modelChoices,
            readiness: [modelID: scenario == "registered-ready" ? .available : .unprepared], tools: [], projects: [], language: nil)
            .first { $0.id == catalog.id })
        // Wrong-kind uses the original exact text identity, never a fallback model.
        let source = scenario == "wrong-kind"
            ? SharedLibraryBrowserEntry(item: catalog.item, selection: .operation(id: operation, modelID: "image:ef52ee019fd1d0e75ae4deb40476ba65989716d7")) : entry
        let issue = SharedLibraryBrowserLogic.insertionIssue(for: source, controller: c, language: nil)
        #expect((issue != nil) == ["wrong-kind"].contains(scenario))
        let provider = SharedLibraryBrowserLogic.dragProvider(for: source, controller: c)
        #expect(provider.hasItemConformingToTypeIdentifier("org.d-workbench.canvas-item") == (issue == nil))
        #expect(provider.canLoadObject(ofClass: NSString.self), "Catalog organization drag remains available")
        // A transfer captured before admission changes (or by an older source)
        // must still be rejected by the actual destination/Controller.
        let captured = issue == nil ? provider : SharedLibraryBrowserLogic.dragProvider(for: source)
        let payload: WorkflowCanvasTransfer = try await withCheckedThrowingContinuation { continuation in
            _ = captured.loadTransferable(type: WorkflowCanvasTransfer.self) { continuation.resume(with: $0) }
        }
        if scenario == "removed" { c.modelChoices = [] }
        if scenario == "changed-target" { c.addBlankGraph(name: "Different target") }
        if scenario == "closed" { c.deactivateAfterClose() }
        let before = c.graphs, stored = await f.store.snapshot(), choices = c.modelChoices, runs = c.runs
        let canvas = WorkflowCanvasView(controller: c, onTextModel: {}, onImageModel: {}, onImport: { _ in },
            onDestination: {}, onPublishText: {}, onReturnText: { _ in }, nodeTags: ModelNodeTagStore(settings: f.settings))
        var commandCalls = 0
        let surface = WorkflowGraphSurface(controller: c, graph: graph, zoom: .constant(1), tool: .constant(.pointer),
            navigationRequest: .constant(nil), viewportInteractionLocked: .constant(false),
            viewContext: .init(projectID: c.projectID, rootGraphID: graph.id, bodyPath: []),
            pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: scenario == "read-only",
            onPlan: { _, _ in }, onDropItem: { value, point in commandCalls += 1; return canvas.dropItem(value, point) })
        let point = CGPoint(x: -140, y: 580)
        let accepted = surface.acceptSurfaceDrop([payload], at: point, scope: scope)
        let succeeds = ["program", "registered-ready", "registered-unprepared", "unregistered", "removed"].contains(scenario)
        #expect(accepted == succeeds)
        #expect(commandCalls == (["changed-target", "read-only", "closed"].contains(scenario) ? 0 : 1))
        if succeeds {
            let added = try #require(c.graph?.nodes.last)
            #expect(c.graph?.nodes.count == graph.nodes.count + 1)
            #expect(added.operationID == (isProgram ? "d.text.input" : operation))
            #expect(added.parameters["modelID"] == (isProgram ? nil : .text(modelID)))
            let layout = try #require(c.graph?.layout.first { $0.nodeID == added.id })
            #expect(layout.x == point.x && layout.y == point.y)
            c.undo(); #expect(c.graphs == before)
        } else {
            #expect(c.graphs == before)
            if ["wrong-kind"].contains(scenario) {
                #expect(c.errorMessage?.contains("身份与操作不匹配") == true)
            }
        }
        #expect(c.modelChoices == choices && c.runs == runs)
        #expect((await f.store.snapshot()).revision == stored.revision, "Drop cannot silently persist or compute")
        try await f.close()
    }

    @Test(arguments: [false, true], [false, true])
    func previewRequiredMap(empty: Bool, continuing: Bool) async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(name: "Map")
        func node(_ id: String) throws -> WorkflowNode {
            try #require(WorkflowRegistry.standard.operation(id)).definition.makeNode()
        }
        var list = try node("d.value.input")
        list.dataConfiguration = .init(value: .list(element: .text, items: empty ? [] : [.init(id: "one", value: .text("a"))]))
        let model = try node("d.model.language"), result = try node("d.value.return")
        var body = WorkflowGraph(nodes: [model, result], connections: [.init(sourceNode: model.id, targetNode: result.id)])
        body.interface = .init(outputs: [.init(name: "result", nodeID: result.id, schema: .text)])
        var map = try node("d.control.map")
        map.control = .map(body: body, continueOnFailure: continuing)
        let plan = try WorkflowPlanCompiler().compile(.init(nodes: [list, map], connections: [.init(sourceNode: list.id, targetNode: map.id)]))
        let issue = await c.previewIssue(in: .init(plan: plan, boundaries: []), allowReuse: false)
        if empty || continuing { #expect(issue == nil) }
        else { #expect(issue?.nodeID == map.id && issue?.code == "state.failure.installedModelRequiredForNode") }
        #expect(c.runs.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test(arguments: [false, true])
    func previewChecksOnlyTheChosenLiteralBranch(selected: Bool) async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(name: "Branch")
        func node(_ id: String) throws -> WorkflowNode {
            try #require(WorkflowRegistry.standard.operation(id)).definition.makeNode()
        }
        func returning(_ value: WorkflowNode) throws -> WorkflowGraph {
            let output = try node("d.value.return")
            var body = WorkflowGraph(nodes: [value, output], connections: [.init(sourceNode: value.id, targetNode: output.id)])
            body.interface = .init(outputs: [.init(name: "result", nodeID: output.id, schema: .text)])
            return body
        }
        var flag = try node("d.value.input"), text = try node("d.value.input")
        flag.dataConfiguration = .init(value: .boolean(selected))
        text.dataConfiguration = .init(value: .text("literal"))
        var branch = try node("d.control.branch")
        branch.control = .branch(predicate: .init(comparison: .equals, value: .boolean(true)),
            then: try returning(node("d.model.language")), otherwise: try returning(text))
        let plan = try WorkflowPlanCompiler().compile(.init(nodes: [flag, branch],
            connections: [.init(sourceNode: flag.id, targetNode: branch.id)]))
        let issue = await c.previewIssue(in: .init(plan: plan, boundaries: []), allowReuse: false)
        if selected { #expect(issue?.nodeID == branch.id && issue?.code == "state.failure.installedModelRequiredForNode") }
        else { #expect(issue == nil) }
        #expect(c.runs.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func missingSoundDisablesAccessibleSubmitAndKeepsPlanOpen() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(name: "Connections")
        let route = try #require(DeclaredModel.routes.first {
            $0.schema.inputs["sourceAudio"] != nil && $0.schema.parameters.contains(where: { $0.id == "mode" })
        })
        c.addNode(operationID: route.id)
        let target = try #require(c.graph?.nodes.last?.id)
        c.setParameter(nodeID: target, key: "mode", value: .text("variation"))
        var draft = try WorkflowWorkspaceRunDraft(controller: c, target: target, mode: 0)
        draft.blocker = await c.previewIssue(in: draft.slice, allowReuse: true)
        draft.checkedBatch = false
        let issue = try #require(draft.blocker)
        try #require(issue.code == "workflow.issue.connectSoundFirst")
        try #require(draft.isCurrent(in: c))

        var closed = 0
        func plan(_ value: WorkflowWorkspaceRunDraft) -> some View {
            WorkflowWorkspaceRunPlan(controller: c, draft: value, close: { closed += 1 },
                preview: { _, _, _, _ in }, options: .constant(.init()),
                recheck: {}, addModel: {}, chooseNested: { _ in })
                .frame(width: 560, height: 460)
        }
        let host = NSHostingView(rootView: plan(draft))
        host.frame = CGRect(x: 0, y: 0, width: 560, height: 460)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        HostingControlClick.presentKeyWindow(window)
        let id = "workflow-run-preview-submit"
        try await host.waitForTestLayout { HostingControlClick.contains(id, in: host) }
        let button = try #require(HostingControlClick.control(id, in: host))
        let label = try #require(button.label)
        let unique = try #require(HostingControlClick.disclosure(label: label, in: host, role: .button))
        #expect(unique.id == id)
        let native = try #require(button.object as? NSView)
        #expect(!native.isAccessibilityEnabled())
        #expect(native.accessibilityHelp() == workbenchIssueSummary(issue, language: nil))
        try #require(HostingControlClick.send(to: button, in: host))
        try await host.waitForTestLayout()
        #expect(closed == 0)
        #expect(c.runs.isEmpty)
        #expect(await f.engine.submissions == 0)

        let graph = try f.runtimeValueGraph()
        let next = try #require(graph.nodes.last?.id)
        var valid = try WorkflowWorkspaceRunDraft(controller: c, target: next, mode: 0)
        valid.blocker = await c.previewIssue(in: valid.slice, allowReuse: true)
        valid.checkedBatch = false
        try #require(valid.blocker == nil && valid.isCurrent(in: c))
        host.rootView = plan(valid)
        try await host.waitForTestLayout { native.window == nil }
        try #require(HostingControlClick.press(id, in: host))
        try await host.waitForTestLayout { closed == 1 && !c.isRunning && c.runs.count == 1 }
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func previewBlocksMissingModeInputBeforeStarting() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(name: "Connections")
        let routes = DeclaredModel.routes.filter {
            $0.schema.inputs["sourceAudio"] != nil && $0.schema.parameters.contains(where: { $0.id == "mode" })
        }
        try #require(!routes.isEmpty)
        for route in routes {
            c.addNode(operationID: route.id)
            let node = try #require(c.graph?.nodes.last)
            try #require(node.operationID == route.id)
            let target = node.id
            for mode in ["variation", "inpaint"] {
                c.setParameter(nodeID: target, key: "mode", value: .text(mode))
                let draft = try WorkflowWorkspaceRunDraft(controller: c, target: target, mode: 0)
                let issue = await c.previewIssue(in: draft.slice, allowReuse: true)
                #expect(issue?.nodeID == target)
                #expect(issue?.port == "sourceAudio")
                #expect(issue?.code == "workflow.issue.connectSoundFirst")
            }
            c.addNode(operationID: route.id)
            let source = try #require(c.graph?.nodes.last?.id)
            try #require(source != target)
            c.connect(source: source, sourcePort: "output", target: target, targetPort: "sourceAudio")
            for mode in ["variation", "inpaint", "generate"] {
                c.setParameter(nodeID: target, key: "mode", value: .text(mode))
                let draft = try WorkflowWorkspaceRunDraft(controller: c, target: target, mode: 0)
                let issue = await c.previewIssue(in: draft.slice, allowReuse: true)
                if mode == "generate" {
                    #expect(issue?.nodeID == target && issue?.port == "sourceAudio")
                    #expect(issue?.code == "workflow.issue.disconnectSoundFirst")
                } else {
                    #expect(issue?.code != "workflow.issue.connectSoundFirst")
                }
            }
        }
        #expect(c.runs.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func previewRejectsMissingConnectionsAndMissingModelsWithoutStarting() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(name: "Preview")
        c.addNode(operationID: "d.image.resize")
        let resize = try #require(c.graph?.nodes.last?.id)
        c.addNode(operationID: "d.image.generate")
        let image = try #require(c.graph?.nodes.last?.id)
        func check(_ target: UUID) async throws -> DIssue? {
            let draft = try WorkflowWorkspaceRunDraft(controller: c, target: target, mode: 0)
            return await c.previewIssue(in: draft.slice, allowReuse: true)
        }
        let wire = try await check(resize)
        #expect(wire?.nodeID == resize && wire?.port == "input" && wire?.code == "workflow.plan.connectInput")
        #expect(try await check(image)?.code == "workflow.input.promptRequired")
        c.addNode(operationID: "d.text.input")
        let text = try #require(c.graph?.nodes.last?.id)
        c.connect(source: text, sourcePort: "output", target: image, targetPort: "prompt")
        let missing = try await check(image)
        #expect(missing?.nodeID == image && missing?.code == "state.failure.installedModelRequiredForNode")
        #expect(try await check(text) == nil)
        #expect(c.runs.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func runtimeProjectionAndViewerReadNeverPublishOrLoseWaitingCall() async throws {
        let f=try await RenderingWorkspaceFixture.make(),c=f.controller
        c.addExample("template");let graph=try #require(c.graph)
        await c.run(target:graph.nodes[3].id,only:false)
        let rows=WorkflowLibraryValue.entries(c,language:nil)
        let waiting=try #require(rows.first { $0.runtimeValue?.call.address.path.contains(.node(graph.nodes[3].id)) == true })
        let projected=try #require(waiting.runtimeValue)
        #expect(projected.isCurrent(in:c))
        #expect(!SharedLibraryBrowserLogic.allows(.add,entry:waiting))
        #expect(!SharedLibraryBrowserLogic.allows(.location,entry:waiting))
        #expect(SharedLibraryBrowserLogic.allows(.preview,entry:waiting))
        let before=await f.store.snapshot()
        let viewer=f.viewer(.init(title:waiting.item.title,subtitle:waiting.item.detail,value:projected.value,call:projected.call,port:projected.port))
        await viewer.load()?.value
        #expect(viewer.exactRecord?.step.status == .waiting)
        #expect(c.services.activity.current?.phase == "waiting" && c.services.activity.current?.finished == true)
        #expect(viewer.text == "Describe a moonlit garden in a restrained editorial tone.")
        c.selectedNodeID=graph.nodes[0].id
        #expect(viewer.target.call == projected.call && viewer.exactRecord?.step.status == .waiting)
        let wrongPort = f.viewer(.init(title: "same visible value", subtitle: "", value: projected.value, call: projected.call, port: "nonexistent"))
        await wrongPort.load()?.value
        #expect(wrongPort.exactRecord == nil)
        wrongPort.suspend()

        #expect((await f.store.snapshot()).revision == before.revision)
        let all = WorkflowLibraryValue.entries(f.controller, language: nil)
        let references = Set(all.compactMap { $0.runtimeValue?.reference })
        let deduplicated = WorkflowLibraryValue.entries(f.controller, language: nil, excludingSaved: references, indexedSaved: try await f.store.libraryMetadataSnapshots())
        let expected = all.filter { entry in
            guard let runtime = entry.runtimeValue, runtime.reference != nil else { return true }
            return (f.controller.runs.first { $0.id == runtime.call.address.runID }?.planCheckpoint?.records ?? []).first { $0.id == runtime.call.stepID && $0.address == runtime.call.address }?.step.status == .waiting
        }
        #expect(deduplicated.map(\.id) == expected.map(\.id))
        viewer.stop();try await f.close()
    }

    @Test(arguments:[false,true]) func viewerLateSuccessOrFailureCannotReplaceNewFullReference(fail:Bool) async throws {
        let f=try await RenderingWorkspaceFixture.make()
        let a=try await f.store.publishWorkflowAsset(data:Data("A 原文".utf8),mediaType:"text/plain",name:"Same",operationID:"d.text.input")
        let b=try await f.store.publishWorkflowAsset(data:Data("B 👩🏽‍🎨".utf8),mediaType:"text/plain",name:"Same",operationID:"d.text.input")
        var waiting:CheckedContinuation<Void,Never>?
        let viewer=WorkflowViewerSession(owner:f.owner,store:f.store,projectID:f.manifest.id,instanceID:f.manifest.effectiveInstanceID,target:f.target(a.record.reference),readText:{ ref in
            let data=try await f.store.workflowText(ref)
            if ref == a.record.reference {
                await withCheckedContinuation { waiting=$0 }
                if fail { throw DIssue("late A failure") }
            }
            return data
        })
        let old=try #require(viewer.load())
        for _ in 0..<100 where waiting == nil { try await Task.sleep(for:.milliseconds(5)) }
        let release=try #require(waiting)
        viewer.replace(f.target(b.record.reference));await viewer.load()?.value
        let current=viewer.generation
        release.resume();await old.value
        #expect(viewer.generation == current && viewer.text == "B 👩🏽‍🎨" && viewer.failure == nil)
        #expect(viewer.metadata?.record?.reference == b.record.reference)
        let second=f.viewer(f.target(a.record.reference));await second.load()?.value
        viewer.stop();#expect(second.text == "A 原文" && second.canRead)
        _ = await f.owner.requestClose()
        #expect(second.load() == nil && second.suspended && !second.canRead)
        var played=false;second.audioAction { played=true };#expect(!played)
        try await f.close()
    }

    @Test func viewerMetadataSaveKeepsOriginalCASButNeverPublishesIntoReplacement() async throws {
        let f=try await RenderingWorkspaceFixture.make()
        let a=try await f.store.publishWorkflowAsset(data:Data("A".utf8),mediaType:"text/plain",name:"A",operationID:"d.text.input")
        let b=try await f.store.publishWorkflowAsset(data:Data("B".utf8),mediaType:"text/plain",name:"B",operationID:"d.text.input")
        await f.owner.refreshAfterFileOperation(store:f.store,instanceID:f.manifest.effectiveInstanceID)
        var waiting:CheckedContinuation<Void,Never>?
        let viewer=WorkflowViewerSession(owner:f.owner,store:f.store,projectID:f.manifest.id,instanceID:f.manifest.effectiveInstanceID,target:f.target(a.record.reference),writeAnnotations:{ expected,name,note,favorite in
            try await f.owner.saveAssetAnnotations(owner:f.store,expected:expected,name:name,note:note,isFavorite:favorite)
            await withCheckedContinuation { waiting=$0 }
        })
        await viewer.load()?.value
        let expected=ProjectAssetEditBaseline(snapshot:try #require(viewer.metadata))
        let save=Task { try await viewer.saveMetadata(expected,nil,"A only",nil) }
        for _ in 0..<100 where waiting == nil { try await Task.sleep(for:.milliseconds(5)) }
        let release=try #require(waiting)
        viewer.replace(f.target(b.record.reference));await viewer.load()?.value
        release.resume();try await save.value
        #expect(viewer.metadata?.asset.id == b.asset.id && viewer.metadata?.asset.note == "")
        #expect(try await f.store.assetMetadataSnapshot(id:a.asset.id).asset.note == "A only")
        await #expect(throws:SharedLibraryError.staleAnnotation) { try await viewer.saveMetadata(expected,nil,"stale",nil) }
        #expect(try await f.store.workflowText(a.record.reference) == "A")
        #expect(try await f.store.workflowText(b.record.reference) == "B")
        viewer.suspend();try await f.close()
    }

    @Test func viewerNativeTextKeepsSelectionAndReadingPositionOnEqualUpdate() async throws {
        let original=String(repeating:"中文 paragraph\n",count:300)
        let host=NSHostingView(rootView:WorkflowViewerText(text:original,query:"",next:0));host.frame=CGRect(x:0,y:0,width:500,height:300)
        func descendants(_ v:NSView)->[NSView] { [v]+v.subviews.flatMap(descendants) }
        host.layoutSubtreeIfNeeded()
        let editor=try #require(descendants(host).compactMap { $0 as? NSTextView }.first)
        editor.setSelectedRange(NSRange(location:50,length:4));editor.enclosingScrollView?.contentView.scroll(to:CGPoint(x:0,y:180))
        let origin=editor.enclosingScrollView?.contentView.bounds.origin
        host.rootView=WorkflowViewerText(text:original,query:"",next:0);host.layoutSubtreeIfNeeded()
        #expect(descendants(host).contains { $0 === editor })
        #expect(editor.selectedRange() == NSRange(location:50,length:4) && editor.enclosingScrollView?.contentView.bounds.origin == origin)
        host.rootView=WorkflowViewerText(text:original,query:"paragraph",next:1);host.layoutSubtreeIfNeeded()
        #expect((editor.string as NSString).substring(with:editor.selectedRange()) == "paragraph")
        #expect(!editor.isEditable && editor.isSelectable)
    }

    @Test(arguments:[false,true]) func viewerRejectsLateReadAfterSameProjectReopen(fail:Bool) async throws {
        let f=try await RenderingWorkspaceFixture.make()
        let asset=try await f.store.publishWorkflowAsset(data:Data("fixed original".utf8),mediaType:"text/plain",name:"same",operationID:"d.text.input")
        var waiting:CheckedContinuation<Void,Never>?
        let old=WorkflowViewerSession(owner:f.owner,store:f.store,projectID:f.manifest.id,instanceID:f.manifest.effectiveInstanceID,target:f.target(asset.record.reference),readText:{ ref in
            let bytes=try await f.store.workflowText(ref)
            await withCheckedContinuation { waiting=$0 }
            if fail { throw DIssue("old reader failure") }
            return bytes
        })
        let read=try #require(old.load())
        for _ in 0..<100 where waiting == nil { try await Task.sleep(for:.milliseconds(5)) }
        let release=try #require(waiting)
        _ = await f.owner.requestClose();await f.owner.openProject(at:f.root.appendingPathComponent("Fixture.dproject"));await f.owner.openWorkflow()
        let store=try #require(f.owner.currentStore),controller=try #require(f.owner.workflow)
        #expect(store !== f.store && controller !== f.controller)
        #expect(f.owner.manifest?.id == f.manifest.id && f.owner.manifest?.effectiveInstanceID == f.manifest.effectiveInstanceID)
        let fresh=WorkflowViewerSession(owner:f.owner,store:store,projectID:f.manifest.id,instanceID:f.manifest.effectiveInstanceID,target:f.target(asset.record.reference))
        await fresh.load()?.value
        release.resume();await read.value
        #expect(!old.canRead && old.text == nil && old.metadata == nil && old.failure == nil)
        #expect(fresh.text == "fixed original" && fresh.metadata?.record?.reference == asset.record.reference && fresh.failure == nil)
        fresh.suspend();old.suspend();try await f.close()
    }

    @Test func viewerWaitingCallIsReadOnlyAndSwitchKeepsTaskDraftsAndOtherReader() async throws {
        let f=try await RenderingWorkspaceFixture.make(),c=f.controller
        c.addExample("template");let graph=try #require(c.graph),target=graph.nodes[3].id
        await c.run(target:target,only:false)
        let arun=try #require(c.runs.last)
        let a=try #require(WorkflowWorkspacePanels.records(in:arun).first { $0.step.node.id == target })
        c.editReviewText(stepID:a.id,text:"draft A")
        await c.run(target:target,only:true)
        let brun=try #require(c.runs.last)
        let b=try #require(WorkflowWorkspacePanels.records(in:brun).first { $0.step.node.id == target })
        c.editReviewText(stepID:b.id,text:"draft B")
        let av=try #require(a.step.outputs.values.first),bv=try #require(b.step.outputs.values.first)
        #expect(a.id != b.id && av == bv)
        let viewer=f.viewer(.init(title:"A",subtitle:"",value:av,call:.init(address:a.address,stepID:a.id),port:a.step.outputs.keys.sorted().first))
        await viewer.load()?.value
        let host=NSHostingView(rootView:WorkflowViewerContent(session:viewer,reopen:{}));host.frame = .init(x:0,y:0,width:800,height:640)
        func descendants(_ v:NSView)->[NSView] { [v]+v.subviews.flatMap(descendants) }
        func editor()->NSTextView? { descendants(host).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "workflow-review-text" } }
        try await host.waitForTestLayout()
        #expect(editor() == nil) // Review drafts belong to the activity task form, never the read-only Viewer.
        let coordinator=WorkflowViewerCoordinator()
        let second=f.viewer(.init(title:"independent",subtitle:"",value:av));await second.load()?.value
        let secondGeneration=second.generation
        coordinator.navigate(.init(title:"B",subtitle:"",value:bv,call:.init(address:b.address,stepID:b.id),port:b.step.outputs.keys.sorted().first),in:viewer)
        try await host.waitForTestLayout()
        #expect(editor() == nil)
        #expect(viewer.exactRecord?.id == b.id && second.generation == secondGeneration && second.target.title == "independent")
        #expect(c.runs.flatMap { WorkflowWorkspacePanels.records(in:$0) }.first { $0.id == a.id }?.step.reviewTextDraft == "draft A")
        viewer.suspend();second.suspend();host.removeFromSuperview();try await f.close()
    }

    @Test(arguments:["image","video","audio"]) func realViewerMediaReadersKeepIndependentContentAndPlayers(kind:String) async throws {
        let f=try await RenderingWorkspaceFixture.make()
        let published:WorkflowPublishedAsset
        if kind == "image" {
            let bitmap=try #require(WorkbenchLocalRenderer.bitmap(width:4,height:3));bitmap.setFillColor(CGColor(gray:0.7,alpha:1));bitmap.fill(.init(x:0,y:0,width:4,height:3))
            let image=try #require(bitmap.makeImage())
            let png=try #require(NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]))
            published=try await f.store.importWorkflowPNG(png,name:"fixture")
        } else {
            let root=try #require(ProcessInfo.processInfo.environment["D_GLASS_EVIDENCE_DIR"])
            published=try await f.store.importWorkflowMediaFile(at:URL(fileURLWithPath:root).appendingPathComponent(kind == "video" ? "synthetic.mp4":"synthetic.wav"))
        }
        let before=await f.store.snapshot(),target=f.target(published.record.reference)
        let one=f.viewer(target),two=f.viewer(target)
        await one.load()?.value;await two.load()?.value
        #expect(one.failure == nil && two.failure == nil)
        #expect(one.metadata?.record?.reference == published.record.reference && two.metadata?.record?.reference == published.record.reference)
        if kind == "image" { #expect(one.image?.width == 4 && two.image?.height == 3) }
        if kind == "video" {
            one.video.replace(url:one.mediaURL,identity:one.generation);two.video.replace(url:two.mediaURL,identity:two.generation)
            #expect(one.video.player !== two.video.player && two.video.player.currentItem != nil)
        }
        if kind == "audio" { #expect(one.audioFormat != nil && two.audioFormat != nil && one.audio.state == .recorded && two.audio.state == .recorded) }
        one.stop()
        #expect(two.canRead && two.metadata?.record?.reference == published.record.reference)
        if kind == "video" { #expect(one.video.player.currentItem == nil && two.video.player.currentItem != nil && two.video.player.rate == 0) }
        if kind == "audio" { two.audioAction { try two.audio.seek(toFrame:1) };#expect(two.audio.positionFrame == 1 && two.failure == nil) }
        #expect((await f.store.snapshot()).revision == before.revision)
        two.suspend();try await f.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_NATIVE_CANVAS_DROP"] == "1"), arguments: [false, true])
    func nativeCanvasDropReceiverAcceptsProgramAndRegisteredModel(model: Bool) async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addExample("template")
        let original = try #require(c.graph)
        let entry: SharedLibraryBrowserEntry
        if model {
            entry = try #require(SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil)
                .first { entry in
                    guard case .operation(let id, _) = entry.selection else { return false }
                    return c.registry.operation(id)?.definition.modelKind == .text
                })
            guard case .operation(_, let id) = entry.selection else { throw DIssue("Missing model") }
            c.modelChoices = [.init(id: try #require(id), kind: .text, displayName: "Registered fixture")]
        } else {
            entry = .init(item: .init(key: "operation:d.text.input", title: "Text", kind: .program, readiness: .available),
                          selection: .operation(id: "d.text.input", modelID: nil))
        }
        let provider = SharedLibraryBrowserLogic.dragProvider(for: entry, controller: c)
        let bytes: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: "org.d-workbench.canvas-item") { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
            }
        }
        let canvas = WorkflowCanvasView(controller: c, onTextModel: {}, onImageModel: {}, onImport: { _ in },
            onDestination: {}, onPublishText: {}, onReturnText: { _ in }, nodeTags: ModelNodeTagStore(settings: f.settings))
        var delivered: [(WorkflowCanvasTransfer, CGPoint)] = []
        let surface = WorkflowGraphSurface(controller: c, graph: original, zoom: .constant(1), tool: .constant(.pointer),
            navigationRequest: .constant(nil), viewportInteractionLocked: .constant(false),
            viewContext: .init(projectID: c.projectID, rootGraphID: original.id, bodyPath: []),
            pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: false,
            onPlan: { _, _ in }, onDropItem: { value, point in delivered.append((value, point)); return canvas.dropItem(value, point) })
        let host = NSHostingView(rootView: surface)
        host.frame = .init(x: 0, y: 0, width: 900, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        // The hidden host had no registered drop owner in its native hit path.
        // Keep this strict probe for an explicitly enabled visible-host run.
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await host.waitForTestLayout { descendants(host).contains { $0 is WorkflowCanvasViewportInput.ProbeView } }
        func descendants(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + descendants($0) } }
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        let scroll = try #require(probe.enclosingScrollView)
        scroll.contentView.scroll(to: .zero); host.layoutSubtreeIfNeeded()
        let local = CGPoint(x: 90, y: 80)
        let point = scroll.contentView.convert(local, to: nil)
        var cursor = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        var receiver: NSView?
        while let view = cursor {
            if view.registeredDraggedTypes.contains(where: { UTType($0.rawValue).map { UTType.workflowCanvasItem.conforms(to: $0) } ?? false }) { receiver = view; break }
            cursor = view.superview
        }
        print("NATIVE_DROP_VIEWS=" + ([host] + descendants(host)).filter { !$0.registeredDraggedTypes.isEmpty }.map { "\(type(of: $0)):\($0.registeredDraggedTypes)" }.joined(separator: ";"))
        let target = try #require(receiver, "A real drop receiver must own the blank canvas point")
        let drag = WorkspaceCanvasDropInfo(bytes: bytes, key: entry.id, window: window, point: point)
        defer { drag.draggingPasteboard.releaseGlobally() }
        #expect(target.draggingEntered(drag).contains(.copy))
        try #require(target.prepareForDragOperation(drag))
        try #require(target.performDragOperation(drag))
        target.concludeDragOperation(drag)
        try await host.waitForTestLayout { !delivered.isEmpty }
        #expect(delivered.count == 1)
        #expect(delivered.first?.0 == (try WorkflowCanvasTransfer.decode(bytes)))
        #expect(c.graph?.nodes.count == original.nodes.count + 1)
        #expect(c.graph?.id == original.id)
        c.undo(); #expect(c.graph == original)
        try await f.close()
    }

    @Test func collectedNoticeKeepsCapturedSourceAfterSelectionAndScopeChange() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let graph = try f.runtimeValueGraph()
        await c.run(target: graph.nodes[0].id, only: false)
        let value = try #require(WorkflowLibraryValue.entries(c, language: nil).compactMap(\.runtimeValue).first)
        let source = try WorkflowRuntimeAssetSource(call: value.call, port: value.port, value: value.value)
        let before = c.runs
        try await c.setCollected([.runtime(source)], collected: true, owner: try #require(c.assetLibraryOwner))
        let entry = try #require(WorkflowLibraryValue.collectedEntries(c, language: nil, library: nil).first)
        let presentation = WorkflowContainerPresentation()
        presentation.selectedScope = .init(runID: value.call.address.runID, path: value.call.address.path)
        presentation.collectionLocation = .init(controller: c, source: .sources([.runtime(source)]), name: "Collected A")
        presentation.previewSelection = ["a different row"]
        presentation.selectedScope = .init(runID: UUID(), path: [.node(UUID())])
        let location = try #require(presentation.collectionLocation)
        #expect(location.source == .sources([.runtime(source)]))
        #expect(location.isCurrent(in: c) && location.includes(entry))
        #expect(c.runs == before)
        _ = await f.owner.requestClose()
        #expect(!location.isCurrent(in: c))
        try await f.close()
    }

    @Test func resourceViewerUsesSameAssetAnnotationOwnerWithoutRegisteringVersion() async throws {
        let f = try await RenderingWorkspaceFixture.make()
        let published = try await f.store.publishWorkflowAsset(data: Data("original bytes".utf8), mediaType: "text/plain", name: "Original", operationID: "d.text.input")
        await f.owner.refreshAfterFileOperation(store: f.store, instanceID: f.manifest.effectiveInstanceID)
        let content = try await f.store.readOnlyAsset(id: published.asset.id)
        let viewer = f.viewer(.init(title: "Original", subtitle: "", resource: content.token))
        await viewer.load()?.value
        let baseline = ProjectAssetEditBaseline(snapshot: try #require(viewer.metadata))
        try await viewer.saveMetadata(baseline, "Renamed", "Note", true)
        #expect(viewer.metadata?.asset.name == "Renamed" && viewer.metadata?.asset.note == "Note")
        let after = try await f.store.readOnlyAsset(content.token)
        #expect(after.data == content.data && after.token == content.token)
        #expect(after.metadata.record == content.metadata.record)
        viewer.stop(); try await f.close()
    }

    @Test func collectionReceiptObservesLateCompletionAndRejectsChangedOwner() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let published = try await f.store.publishWorkflowAsset(data: Data("original".utf8), mediaType: "text/plain", name: "Receipt", operationID: "d.text.input")
        await c.load()
        let owner = try #require(c.assetLibraryOwner), sources: [WorkflowLibrarySource] = [.asset(published.record.reference)]
        let id = try await c.requestCollection(sources, owner: owner, folderID: nil, requestID: UUID())
        var feedback = SharedLibraryCollectionFeedback(requestID: id,
            context: .init(controller: c, source: .sources(sources), name: "Captured"))
        feedback.acknowledgeCompletion(in: c)
        #expect(feedback.status(in: c) == .pending && !feedback.durablyCompleted)
        var release: CheckedContinuation<Void, Never>?
        let drain = Task { @MainActor in
            await c.processCollectionRequests { _ in await withCheckedContinuation { release = $0 } }
        }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(1)) { release != nil }
        let gate = try #require(release)
        // A second drain returns immediately while the existing owner is busy.
        // The receipt must keep observing that owner's later durable completion.
        await c.processCollectionRequests { _ in Issue.record("Second drain must not classify") }
        #expect(feedback.status(in: c) == .pending)
        await confirmation("existing request wakes its presentation") { changed in
            withObservationTracking { _ = feedback.status(in: c) } onChange: { changed() }
            gate.resume(); await drain.value
        }
        feedback.acknowledgeCompletion(in: c)
        #expect(feedback.status(in: c) == .completed && feedback.durablyCompleted)
        let other = try await RenderingWorkspaceFixture.make()
        #expect(feedback.status(in: other.controller) == .obsolete)
        let missing = SharedLibraryCollectionFeedback(requestID: "different", context: feedback.context)
        #expect(missing.status(in: c) == .obsolete)
        let failedID = try await c.requestCollection(sources, owner: owner, folderID: UUID(), requestID: UUID())
        let failed = SharedLibraryCollectionFeedback(requestID: failedID, context: feedback.context)
        await c.processCollectionRequests { _ in throw DIssue("controlled classification failure") }
        // The collection receipt carries the stable presentation cause, not the Swift type name.
        #expect(failed.status(in: c) == .failed(.init("controlled classification failure", code: "container.issue.collectionClassifyPending", arguments: ["causeCode": "workflow.stepStatus.failed"])))
        #expect(feedback.status(in: c) == .completed)
        #expect(await f.engine.submissions == 0)
        try await other.close(); try await f.close()
        #expect(feedback.status(in: c) == .obsolete)
    }

    @Test func batchAttemptLocationSeparatesSameNamedOutputsAndViewerLanguageKeepsContent() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let graph = try f.runtimeValueGraph()
        let id = try await c.createBatchStage(selection: .through(graph.nodes[0].id), pins: [], repetitions: 2,
            expectedGraphID: graph.id, expectedRevision: graph.revision)
        await c.runBatchStage(id)
        let stage = try #require(c.batchStages.first { $0.id == id })
        #expect(stage.attempts.count == 2 && stage.attempts.allSatisfy { $0.state == .completed })
        let rows = WorkflowLibraryValue.entries(c, language: nil)
        let a = stage.attempts[0], b = stage.attempts[1]
        let scope = WorkflowLibraryContext(controller: c, source: .attempt(stage: id, attempt: a.id, run: a.runID), name: "Same")
        let wrong = WorkflowLibraryContext(controller: c, source: .attempt(stage: id, attempt: a.id, run: b.runID), name: "Same")
        #expect(scope.isCurrent(in: c) && !wrong.isCurrent(in: c))
        let located = rows.filter(scope.includes)
        #expect(!located.isEmpty && located.allSatisfy { $0.runtimeValue?.call.address.runID == a.runID })
        let other = rows.filter { $0.runtimeValue?.call.address.runID == b.runID }
        #expect(!other.isEmpty && Set(located.map(\.id)).isDisjoint(with: other.map(\.id)))
        let value = try #require(located.first { $0.runtimeValue?.annotationIdentity != nil }?.runtimeValue)
        let viewer = f.viewer(.init(title: "captured label", subtitle: "captured status", value: value.value, call: value.call, port: value.port, usesCallTitle: true))
        await viewer.load()?.value
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let original = viewer.target, body = viewer.text, generation = viewer.generation, runs = c.runs
        let chinese = viewer.displayTitle(language) + viewer.displaySubtitle(language)
        try language.select("en")
        #expect(viewer.displayTitle(language) + viewer.displaySubtitle(language) != chinese)
        #expect(viewer.target.call == original.call && viewer.target.value == original.value && viewer.text == body && viewer.generation == generation && c.runs == runs)
        #expect(await f.engine.submissions == 0)
        viewer.stop(); try await f.close()
    }

    @Test func viewerAnnotationLifecyclePinsTargetAndKeepsOtherEditorGate() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let graph = try f.runtimeValueGraph()
        await c.run(target: graph.nodes[0].id, only: false)
        let value = try #require(WorkflowLibraryValue.entries(c, language: nil).first { $0.runtimeValue?.annotationIdentity != nil }?.runtimeValue)
        let viewer = f.viewer(.init(title: "Original", subtitle: "", value: value.value, call: value.call, port: value.port))
        await viewer.load()?.value
        let model = WorkbenchModel(projectSession: f.owner), target = viewer.target, generation = viewer.generation
        model.beginEditing() // A separate workbench editor must keep its own close gate.
        viewer.beginAnnotationEditing(model: model)
        viewer.beginAnnotationEditing(model: model) // duplicate appearance is idempotent
        #expect(viewer.editingAnnotations && model.hasPendingEditor)
        viewer.replace(.init(title: "Other", subtitle: "", value: .data(.text("Other"))))
        #expect(viewer.load() == nil && viewer.target.call == target.call && viewer.target.value == target.value && viewer.generation == generation)
        _ = await f.owner.requestClose() // Simulate an owner becoming unavailable outside the normal gated UI.
        viewer.reconcile()
        #expect(viewer.runtimeAnnotationTarget == value && !viewer.canRead && viewer.editingAnnotations)
        viewer.endAnnotationEditing()
        #expect(model.hasPendingEditor && !viewer.editingAnnotations)
        model.endEditing(); #expect(!model.hasPendingEditor)
        viewer.endAnnotationEditing(); #expect(!model.hasPendingEditor)
        viewer.stop(); try await f.close()
    }

    @Test func viewerFailedAnnotationWriteAfterSuspensionStillReportsFailureToEditor() async throws {
        let f = try await RenderingWorkspaceFixture.make()
        let published = try await f.store.publishWorkflowAsset(data: Data("immutable".utf8), mediaType: "text/plain", name: "Original", operationID: "d.text.input")
        var waiting: CheckedContinuation<Void, any Error>?
        let viewer = WorkflowViewerSession(owner: f.owner, store: f.store, projectID: f.manifest.id, instanceID: f.manifest.effectiveInstanceID,
            target: f.target(published.record.reference), writeAnnotations: { _, _, _, _ in
                try await withCheckedThrowingContinuation { waiting = $0 }
            })
        await viewer.load()?.value
        let expected = ProjectAssetEditBaseline(snapshot: try #require(viewer.metadata))
        let model = WorkbenchModel(projectSession: f.owner)
        viewer.beginAnnotationEditing(model: model)
        let save = Task { try await viewer.saveMetadata(expected, "recoverable draft", nil, nil) }
        try await waitForTestState(.milliseconds(500)) { waiting != nil }
        let release = try #require(waiting)
        viewer.suspend()
        release.resume(throwing: SharedLibraryError.externalChange)
        await #expect(throws: SharedLibraryError.externalChange) { try await save.value }
        #expect(viewer.editingAnnotations && model.hasPendingEditor && viewer.metadata?.asset.name == "Original")
        #expect(try await f.store.workflowText(published.record.reference) == "immutable")
        viewer.endAnnotationEditing(); viewer.stop(); try await f.close()
    }

    @Test func externalCanvasFileDropUsesNodeBoundaryAndCapturedScope() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addExample("template")
        let graph = try #require(c.graph), node = try #require(graph.nodes.first)
        let scope = WorkflowCanvasScope(rootGraphID: graph.id, rootRevision: graph.revision, graphID: graph.id, bodyPath: [], projectID: c.projectID, instanceID: c.projectInstanceID)
        var received: [CGPoint] = []
        let surface = WorkflowGraphSurface(controller: c, graph: graph, zoom: .constant(1), tool: .constant(.hand),
            navigationRequest: .constant(nil), viewportInteractionLocked: .constant(false),
            viewContext: .init(projectID: c.projectID, rootGraphID: graph.id, bodyPath: []),
            pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: false,
            onPlan: { _, _ in }, onDropCanvasFile: { _, point in received.append(point); return true })
        let geometry = WorkflowGraphGeometry(graph: graph, tools: c.tools, registry: c.registry)
        let frame = try #require(WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: [:])[node.id])
        let onNode = geometry.rawPoint(forDisplayPoint: CGPoint(x: frame.midX, y: frame.midY))
        let file = f.root.appendingPathComponent("input.png"), blank = CGPoint(x: -2000, y: -2000)
        let nodeDrop = await surface.acceptFileDrop([file], at: onNode, scope: scope)
        #expect(nodeDrop && received.isEmpty)
        let blankDrop = await surface.acceptFileDrop([file], at: blank, scope: scope)
        #expect(blankDrop && received == [blank])
        let multiDrop = await surface.acceptFileDrop([file, file], at: blank, scope: scope)
        #expect(!multiDrop)
        c.addBlankGraph(name: "changed")
        let staleDrop = await surface.acceptFileDrop([file], at: blank, scope: scope)
        #expect(!staleDrop && received == [blank])
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test(arguments: [CGFloat(1), 1.5])
    func surfaceLibraryPortDropUsesVisibleHostAndOneUndo(zoom: CGFloat) async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addExample("template")
        let model = try #require(c.graph?.nodes.first { $0.operationID == "d.text.template" })
        for connection in try #require(c.graph).connections { c.disconnect(connection.id) }
        let file = f.root.appendingPathComponent("port.txt")
        try Data("port fixture".utf8).write(to: file)
        let published = try await f.store.importWorkflowFile(at: file)
        let owner = WorkflowAssetLibraryOwner(projectID: f.manifest.id, instanceID: f.manifest.effectiveInstanceID)
        let transfer = WorkflowCanvasTransfer.library(owner: owner, sources: [.asset(published.record.reference)])
        let original = try #require(c.graph)
        var measuredCenters: [WorkflowPortIdentity: CGPoint] = [:]
        var measuredSizes: [UUID: CGSize] = [:]
        let surface = WorkflowGraphSurface(controller: c, graph: original, zoom: .constant(zoom), tool: .constant(.pointer),
            navigationRequest: .constant(nil), viewportInteractionLocked: .constant(false),
            viewContext: .init(projectID: c.projectID, rootGraphID: original.id, bodyPath: []),
            pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: false,
            onPlan: { _, _ in }, nodeSizeObserver: { measuredSizes[$0] = $1 },
            portCenterObserver: { measuredCenters = $0 }, onDropItem: { _, _ in false })
        let host = NSHostingView(rootView: surface)
        host.frame = .init(x: 0, y: 0, width: 1600, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await host.waitForTestLayout { measuredCenters.keys.contains { $0.nodeID == model.id && $0.input && $0.port == "input" } }
        func descendants(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + descendants($0) } }
        let receiver = try #require(descendants(host).compactMap { $0 as? WorkflowPortDragView }
            .first { $0.port?.nodeID == model.id && $0.port?.input == true && $0.port?.port == "input" })
        let center = CGPoint(x: receiver.bounds.midX, y: receiver.bounds.midY)
        #expect(receiver.hitTest(receiver.convert(center, to: receiver.superview)) === receiver)
        #expect(!receiver.registeredDraggedTypes.contains(.init("org.d-workbench.canvas-item")))
        let scope = try #require(receiver.scope), port = try #require(receiver.port)
        let preview = WorkflowLibraryDropPreview()
        let measuredCenter = try #require(measuredCenters[port])
        let map = WorkflowLibraryDropHitMap(graph: original, geometry: WorkflowGraphGeometry(graph: original, tools: c.tools, registry: c.registry), centers: measuredCenters, sizes: measuredSizes)
        #expect(map.hit(measuredCenter) == .port(port), "Measured host port center must resolve through the actual drop hit map")
        #expect(map.hit(.init(x: measuredCenter.x - 12, y: measuredCenter.y)) != .port(port))
        preview.begin(nil, scope: scope, hit: map.hit, assess: { value, port in
            WorkflowLibraryPortDrop.admission(value, port: port, scope: scope, controller: c)
        })
        #expect(WorkflowLibraryPortDrop.admission(transfer, port: port, scope: scope, controller: c) == .ready)
        #expect(c.graph == original, "Hover must not pin assets or edit the graph")
        try #require(preview.consume(scope: scope))
        try #require(WorkflowLibraryPortDrop.submit(transfer, port: port, scope: scope, controller: c, language: nil))
        #expect(!preview.consume(scope: scope), "The same surface delivery is consumed once")
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(20)) { c.graph?.nodes.count != original.nodes.count }
        let after = try #require(c.graph)
        #expect(c.errorMessage == nil)
        #expect(after.nodes.count == original.nodes.count + 1 && after.connections.count == original.connections.count + 1)
        #expect(after.connections.contains { $0.targetNode == model.id && $0.targetPort == "input" })
        c.undo(); #expect(c.graph == original)
        #expect((await f.engine.submissions) == 0)
        try await f.close()
    }

    @Test func surfaceLibraryPortAdmissionRejectsOccupiedStaleAndMultipleWithoutMutation() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addExample("template")
        let model = try #require(c.graph?.nodes.first { $0.operationID == "d.text.template" })
        let occupied = try #require(c.graph), port = WorkflowPortIdentity(nodeID: model.id, port: "input", input: true)
        func scope() throws -> WorkflowCanvasScope {
            let g = try #require(c.graph)
            return .init(rootGraphID: g.id, rootRevision: g.revision, graphID: g.id, bodyPath: [], projectID: c.projectID, instanceID: c.projectInstanceID)
        }
        let owner = try #require(c.assetLibraryOwner)
        let ref = WorkflowAssetReference(projectID: owner.projectID, assetID: UUID(), kind: .text, sha256: String(repeating: "a", count: 64))
        let transfer = WorkflowCanvasTransfer.library(owner: owner, sources: [.asset(ref)])
        #expect(WorkflowLibraryPortDrop.admission(transfer, port: port, scope: try scope(), controller: c) == .blocked("container.dropOccupied"))
        var reported: [String] = []
        #expect(WorkflowLibraryPortDrop.submit(transfer, port: port, scope: try scope(), controller: c, language: nil, onIssue: { reported.append($0.reason) }))
        #expect(reported.count == 1 && reported.first == c.errorMessage)
        let issue = WorkflowLibraryDropIssue(scope: try scope(), message: try #require(reported.first))
        #expect(issue.isVisible(in: try scope()))
        let capturedIssueScope = try scope()
        let other = WorkflowCanvasScope(rootGraphID: capturedIssueScope.rootGraphID, rootRevision: capturedIssueScope.rootRevision,
            graphID: UUID(), bodyPath: [], projectID: capturedIssueScope.projectID, instanceID: capturedIssueScope.instanceID)
        #expect(!issue.isVisible(in: other), "A late failure cannot appear on another selected graph")
        let presentation = WorkflowLibraryDropIssues()
        let first = presentation.begin(scope: capturedIssueScope)
        let second = presentation.begin(scope: capturedIssueScope)
        presentation.report("late first", scope: capturedIssueScope, token: first)
        #expect(presentation.issue == nil)
        presentation.report("second", scope: capturedIssueScope, token: second)
        #expect(presentation.issue?.message == "second")
        // An insertion changes revision before its asynchronous persistence completes.
        // Its save failure still belongs to the same displayed canvas, not a stale graph.
        let afterEdit = WorkflowCanvasScope(rootGraphID: capturedIssueScope.rootGraphID, rootRevision: UUID(),
            graphID: capturedIssueScope.graphID, bodyPath: capturedIssueScope.bodyPath,
            projectID: capturedIssueScope.projectID, instanceID: capturedIssueScope.instanceID)
        presentation.report("save failed after insertion", code: "metadata.error.duplicateName", arguments: ["name": "Retained tag"], scope: afterEdit, token: second)
        #expect(presentation.issue?.message == "save failed after insertion")
        #expect(presentation.issue?.code == "metadata.error.duplicateName" && presentation.issue?.arguments["name"] == "Retained tag")
        #expect(presentation.issue?.isVisible(in: afterEdit) == true)
        #expect(presentation.token(for: afterEdit) == second)
        #expect(presentation.issue?.isVisible(in: other) == false)
        presentation.report("captured save failure", scope: capturedIssueScope, token: second)
        #expect(presentation.issue?.isVisible(in: afterEdit) == true, "The real async callback retains the pre-edit scope")
        presentation.clear()
        presentation.report("after dismissal", scope: capturedIssueScope, token: second)
        #expect(presentation.issue == nil && presentation.token(for: capturedIssueScope) == nil)
        c.errorMessage = nil
        #expect(c.graph == occupied)
        for connection in occupied.connections { c.disconnect(connection.id) }
        let original = try #require(c.graph), captured = try scope()
        #expect(WorkflowLibraryPortDrop.admission(nil, port: port, scope: captured, controller: c) == .checking)
        #expect(WorkflowLibraryPortDrop.admission(transfer, port: port, scope: captured, controller: c) == .ready)
        let image = WorkflowAssetReference(projectID: owner.projectID, assetID: UUID(), kind: .image, sha256: String(repeating: "b", count: 64))
        #expect(WorkflowLibraryPortDrop.admission(.library(owner: owner, sources: [.asset(image)]), port: port, scope: captured, controller: c) == .blocked("container.dropIncompatible"))
        for invalid in [WorkflowCanvasTransfer.operation(id: "d.text.input", modelID: nil),
                        .library(owner: .init(projectID: owner.projectID, instanceID: UUID()), sources: [.asset(ref)]),
                        .library(owner: owner, sources: [.asset(ref), .asset(image)])] {
            #expect(!WorkflowLibraryPortDrop.admission(invalid, port: port, scope: captured, controller: c).permitsDrop)
        }
        #expect(c.graph == original && c.runs.isEmpty)
        c.addBlankGraph(name: "changed")
        #expect(!WorkflowLibraryPortDrop.admission(transfer, port: port, scope: captured, controller: c).permitsDrop)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func surfaceDropPortGeometryKeepsEllipseAndFrontNodeOcclusion() throws {
        let a = try #require(WorkflowRegistry.standard.operation("d.text.template")).definition.makeNode()
        var b = a; b.id = UUID()
        let graph = WorkflowGraph(name: "drop", nodes: [a], layout: [.init(nodeID: a.id, x: 200, y: 100)])
        let geometry = WorkflowGraphGeometry(graph: graph)
        let frame = try #require(WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: [:])[a.id])
        let center = CGPoint(x: frame.minX + 1, y: frame.minY + 60)
        let port = WorkflowPortIdentity(nodeID: a.id, port: "input", input: true)
        #expect(WorkflowLibraryDropTarget.hit(center, graph: graph, geometry: geometry, centers: [port: center], sizes: [:]) == .port(port))
        #expect(WorkflowLibraryDropTarget.hit(.init(x: center.x + 10, y: center.y + 10), graph: graph, geometry: geometry, centers: [port: center], sizes: [:]) == .blocked)
        #expect(WorkflowLibraryDropTarget.hit(.init(x: -1000, y: -1000), graph: graph, geometry: geometry, centers: [port: center], sizes: [:]) == .canvas)
        var covered = graph; covered.nodes.append(b); covered.layout.append(.init(nodeID: b.id, x: 200, y: 100))
        #expect(WorkflowLibraryDropTarget.hit(center, graph: covered, geometry: WorkflowGraphGeometry(graph: covered), centers: [port: center], sizes: [:]) == .blocked)
    }

    @Test func surfaceDropPreviewIsBoundedAndLateCallbacksCannotRestoreExitedState() async throws {
        let project = UUID(), owner = WorkflowAssetLibraryOwner(projectID: project, instanceID: UUID())
        let value = WorkflowCanvasTransfer.library(owner: owner, sources: [.asset(.init(projectID: project, assetID: UUID(), kind: .text, sha256: String(repeating: "a", count: 64)))])
        let bytes = try value.encoded(), provider = NSItemProvider(), sourceProgress = Progress(totalUnitCount: 1)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.workflowCanvasItem.identifier, visibility: .ownProcess) { completion in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { completion(bytes, nil) }; return sourceProgress
        }
        let preview = WorkflowLibraryDropPreview(), port = WorkflowPortIdentity(nodeID: UUID(), port: "input", input: true)
        let scope = WorkflowCanvasScope(rootGraphID: UUID(), rootRevision: UUID(), graphID: UUID(), bodyPath: [], projectID: project, instanceID: owner.instanceID)
        var checks = 0
        preview.begin(provider, scope: scope, hit: { _ in .port(port) }, assess: { _, _ in checks += 1; return .checking })
        preview.move(to: .init(x: 10, y: 10)); preview.move(to: .init(x: 11, y: 10))
        #expect(checks == 1)
        preview.clear(); #expect(!preview.consume(scope: scope), "Exit invalidates delayed performDrop")
        #expect(!sourceProgress.isCancelled, "Hover exit must not cancel the source's shared capture")
        try await Task.sleep(for: .milliseconds(100))
        #expect(preview.value == nil && preview.location == nil && preview.feedback == nil)
        preview.begin(nil, scope: scope, hit: { _ in .port(port) }, assess: { _, _ in .checking })
        #expect(preview.consume(scope: scope)); preview.clear(); #expect(!preview.consume(scope: scope))
        preview.begin(nil, scope: scope, hit: { _ in .port(port) }, assess: { _, _ in .checking })
        preview.move(to: .zero); #expect(preview.feedback == .blocked("container.dropTarget"), "External files cannot claim port compatibility")
        let operation = NSItemProvider(), operationBytes = try WorkflowCanvasTransfer.operation(id: "d.text.input", modelID: nil).encoded()
        operation.registerDataRepresentation(forTypeIdentifier: UTType.workflowCanvasItem.identifier, visibility: .ownProcess) { completion in completion(operationBytes, nil); return nil }
        preview.begin(operation, scope: scope, hit: { _ in .port(port) }, assess: { _, _ in .checking })
        preview.move(to: .zero)
        try await waitForTestState(.seconds(1)) { preview.value != nil }
        #expect(preview.value != nil && preview.feedback == nil, "An operation drag must not advertise an asset connection")
    }

    @Test func collectionRuleDraftProtectsEffectiveChangesAndRetriesOnlySave() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), initial = try #require(c.canvasInsertionTarget())
        var saves = 0
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: initial, flush: {
            saves += 1
            if saves == 1 { throw CocoaError(.fileWriteNoPermission) }
            try await c.saveExplicitEdits()
        })
        #expect(!draft.dirty)
        draft.enabled = true; #expect(draft.dirty)
        draft.enabled = false; draft.folderID = UUID(); #expect(!draft.dirty, "Disabled folder is not an effective rule change")
        draft.folderID = nil; draft.enabled = true
        await #expect(throws: DIssue.self) { try await draft.save() }
        #expect(draft.dirty && draft.applied && !draft.saving && draft.failure?.code == "container.issue.ruleSave")
        let appliedRevision = try #require(c.graph?.revision)
        #expect(c.graph?.nodes.last?.collectionRule == draft.value)
        let appliedRule = c.graph?.nodes.last?.collectionRule
        try await draft.save()
        #expect(saves == 2 && c.graph?.revision == appliedRevision && draft.failure == nil && !draft.dirty)
        #expect(c.graph?.nodes.last?.collectionRule == appliedRule)
        #expect(c.runs.isEmpty && c.collectionRequests.isEmpty)
        let requests = await f.engine.submissions; #expect(requests == 0)
        c.undo(); #expect(c.graph?.nodes.last?.collectionRule == nil, "One edit, even after save retry")
        try await f.close()
    }

    @Test func unchangedCollectionRuleFailureStillOffersSaveRetry() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), target = try #require(c.canvasInsertionTarget())
        var calls = 0
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: target, flush: {
            calls += 1
            if calls == 1 { throw CocoaError(.fileWriteNoPermission) }
            try await c.saveExplicitEdits()
        })
        #expect(!draft.retriesSaving && !draft.dirty)
        await #expect(throws: DIssue.self) { try await draft.save() }
        #expect(draft.retriesSaving && !draft.applied && draft.failure != nil)
        try await draft.save()
        #expect(calls == 2 && draft.saved && draft.failure == nil && c.graph?.nodes.last?.collectionRule == nil)
        #expect(c.runs.isEmpty && c.collectionRequests.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func collectionRuleDraftRejectsChangedOwnerAndDuplicateInFlightSave() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), target = try #require(c.canvasInsertionTarget())
        var completion: CheckedContinuation<Void, Never>?
        var saves = 0
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: target, flush: {
            saves += 1; await withCheckedContinuation { completion = $0 }
        })
        draft.enabled = true
        let task = Task { try await draft.save() }
        for _ in 0..<50 where completion == nil { await Task.yield() }
        let release = try #require(completion)
        #expect(draft.saving && draft.applied)
        await #expect(throws: DIssue.self) { try await draft.save() }
        #expect(saves == 1)
        c.addBlankGraph(name: "Different exact graph")
        release.resume()
        try await task.value
        #expect(!draft.dirty && draft.saved && draft.failure == nil && c.graph?.nodes.isEmpty == true)
        #expect(c.runs.isEmpty && c.collectionRequests.isEmpty)
        try await f.close()
    }

    @Test func collectionRuleRetrySurvivesUnrelatedLayoutAndNavigationWithoutReapplying() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), original = try #require(c.graph?.id)
        var saves = 0
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: try #require(c.canvasInsertionTarget()), flush: {
            saves += 1; if saves == 1 { throw CocoaError(.fileWriteNoPermission) }
            try await c.saveExplicitEdits()
        })
        draft.enabled = true
        await #expect(throws: (any Error).self) { try await draft.save() }
        let appliedRule = try #require(c.graph?.nodes.first?.collectionRule)
        c.moveNodes([.init(nodeID: node.id, x: 90, y: 120)], target: try #require(c.canvasInsertionTarget())); c.addBlankGraph(name: "Other")
        let other = c.graph
        #expect(draft.dirty && !draft.allowsDiscard)
        try await draft.save()
        #expect(!draft.dirty && saves == 2 && c.graph == other)
        #expect(c.graphs.first(where: { $0.id == original })?.nodes.first?.collectionRule == appliedRule)
        #expect(c.runs.isEmpty && c.collectionRequests.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func collectionRuleTagDraftKeepsPendingInputAndOnlyCreatesOnEnabledSave() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), target = try #require(c.canvasInsertionTarget())
        let library = try SharedLibraryStore(fileURL: f.root.appendingPathComponent("tags.json"))
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: target, tagStore: library)
        draft.enabled = true; draft.tagName = "unfinished"
        #expect(draft.dirty)
        await #expect(throws: DIssue.self) { try await draft.save() }
        #expect(!draft.applied && !draft.saved && library.metadata.tags.isEmpty)
        draft.tagName = ""; draft.newTagNames = ["new"]
        draft.enabled = false
        try await draft.save()
        #expect(library.metadata.tags.isEmpty && c.graph?.nodes.last?.collectionRule == nil)
        let again = WorkflowCollectionRuleDraft(controller: c, node: try #require(c.graph?.nodes.last), target: try #require(c.canvasInsertionTarget()), tagStore: library)
        again.enabled = true; again.newTagNames = ["new"]
        try await again.save()
        let tags = try #require(c.graph?.nodes.last?.collectionRule?.tagIDs)
        #expect(tags.count == 1 && Set(library.metadata.tags.keys) == tags)
        let cold = try SharedLibraryStore(fileURL: f.root.appendingPathComponent("tags.json"))
        #expect(Set(cold.metadata.tags.keys) == tags)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func collectionRuleTagDraftRejectsMissingStoreAndDeletedTag() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), target = try #require(c.canvasInsertionTarget())
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: target)
        draft.enabled = true; draft.newTagNames = ["retained"]
        await #expect(throws: DIssue.self) { try await draft.save() }
        #expect(draft.dirty && !draft.applied && draft.newTagNames == ["retained"])
        let store = try SharedLibraryStore()
        let stale = WorkflowCollectionRuleDraft(controller: c, node: node, target: target, tagStore: store)
        stale.enabled = true; stale.tagIDs = [UUID()]
        await #expect(throws: DIssue.self) { try await stale.save() }
        #expect(stale.failure?.code == "container.issue.tagChanged" && !stale.applied)
        try await f.close()
    }

    @Test func collectionRuleDuplicateNameKeepsCauseAndDraftInBothLanguages() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let store = try SharedLibraryStore(fileURL: f.root.appendingPathComponent("duplicate-tags.json"))
        let name = "Same tag · 同一标签"
        _ = try store.createTags([name])
        let draft = WorkflowCollectionRuleDraft(controller: c, node: try #require(c.graph?.nodes.last),
            target: try #require(c.canvasInsertionTarget()), tagStore: store)
        draft.enabled = true; draft.newTagNames = [name]
        let graph = c.graph
        await #expect(throws: DIssue.self) { try await draft.save() }
        let failure = try #require(draft.failure)
        #expect(failure.code == "metadata.error.duplicateName" && failure.arguments?["name"] == name)
        #expect(!draft.applied && !draft.saved && draft.newTagNames == [name] && c.graph == graph)
        #expect(store.metadata.tags.count == 1 && c.runs.isEmpty)
        for locale in ["en", "zh-Hans"] {
            let shown = workbenchIssueSummary(failure, language: UILanguageStore(preferredLanguages: [locale]))
            #expect(shown.contains(name) && !shown.contains("{name}"))
        }
        draft.newTagNames = ["Different tag"]
        try await draft.save()
        #expect(draft.saved && draft.failure == nil && store.metadata.tags.count == 2)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

    @Test func collectionRuleSaveRetryPreservesKnownSystemCauseWithoutReapplying() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let cause = AudioMediaError.invalidMedia("Raw system diagnostic", presentationCode: "media.audio.invalidMedia.audioFileTypeReadFailed", arguments: ["status": "-54"])
        var calls = 0
        let draft = WorkflowCollectionRuleDraft(controller: c, node: try #require(c.graph?.nodes.last),
            target: try #require(c.canvasInsertionTarget()), flush: {
                calls += 1
                if calls == 1 { throw cause }
                try await c.saveExplicitEdits()
            })
        draft.enabled = true
        await #expect(throws: DIssue.self) { try await draft.save() }
        let failure = try #require(draft.failure), applied = c.graph
        #expect(failure.arguments?["status"] == "-54" && draft.applied && !draft.allowsDiscard)
        for locale in ["en", "zh-Hans"] {
            let shown = workbenchIssueSummary(failure, language: UILanguageStore(preferredLanguages: [locale]))
            #expect(shown.contains("-54") && !shown.contains("{status}"))
        }
        try await draft.save()
        #expect(calls == 2 && c.graph == applied && draft.saved && draft.failure == nil)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }
}
