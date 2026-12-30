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

@MainActor final class MetadataHostProbeState {
    var starts = 0
    var updates = 0
    var gateHits = 0
}
struct MetadataHostProbe: NSViewRepresentable {
    let state: MetadataHostProbeState
    func makeNSView(context: Context) -> NSTextField {
        state.starts += 1; context.environment.metadataEditorLifecycle.begin()
        let field = NSTextField(string: "retained editor")
        return field
    }
    func updateNSView(_ view: NSTextField, context: Context) {
        state.updates += 1; context.environment.metadataEditorLifecycle.begin()
    }
}

@Suite(.serialized) @MainActor struct WorkflowWorkspacePresentationTests {
    @Test func repeatedInnerModelUsesParentAndBranchSlots() throws {
        let model = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        let body = WorkflowPlan(graphID: UUID(), graphRevision: UUID(), steps: [.init(node: model, inputs: [])])
        let outer = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition
        let parent = WorkflowPlannedStep(node: outer.makeNode(), inputs: [],
            kind: .branch(predicate: .init(comparison: .exists), then: body, otherwise: body))
        let rows = WorkflowWorkspaceRunDraft.nestedSteps(parent)
        try #require(rows.count == 2)
        #expect(rows[0].node.id == rows[1].node.id)
        #expect(rows.map { $0.path.first?.slot } == ["then", "otherwise"])
        #expect(rows.allSatisfy { $0.path.first?.nodeID == parent.id && $0.depth == 1 })
    }

    @Test func retainedVisibilityDefersKeyLoopWorkAndCoalescesLatestRequest() async throws {
        let host = RetainedNativeHostingView(rootView: Color.clear)
        host.setInitialVisibility(true)
        host.frame = .init(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        let button = NSButton(title: "Retained hit target", target: nil, action: nil)
        button.frame = .init(x: 20, y: 20, width: 180, height: 32)
        host.addSubview(button)
        let hitPoint = CGPoint(x: 40, y: 30)
        _ = try #require(host.hitTest(hitPoint), "Open pane must actually accept this point before testing closure")
        func drain() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        host.requestVisibility(false)
        #expect(!host.isHidden, "Native key-loop work must not run inside updateNSView")
        #expect(host.hitTest(hitPoint) == nil, "Closing pane rejects mouse input immediately")
        host.requestVisibility(true)
        await drain()
        #expect(!host.isHidden, "A superseded close must not transiently release editor focus")
        #expect(host.hitTest(hitPoint) != nil)
        host.requestVisibility(false); host.requestVisibility(true); host.requestVisibility(false)
        await drain()
        #expect(host.isHidden)
        host.requestVisibility(true); host.invalidateVisibility()
        await drain()
        #expect(host.isHidden, "Dismantled host must not apply an obsolete open")
        #expect(host.hitTest(.init(x: 10, y: 10)) == nil)
        let initial = RetainedNativeHostingView(rootView: Color.clear)
        initial.setInitialVisibility(false)
        #expect(initial.isHidden, "Initially inactive panes must never enter the native key loop")
    }

    @Test(arguments: [false, true]) func retainedSiblingSwitchReleasesFocusWithoutReplacingEditors(preserveSize: Bool) async throws {
        func pane(_ firstVisible: Bool) -> some View {
            ZStack {
                RetainedContentHost(content: NativeTextEditor(value: "first", editEpoch: 0,
                    isEditable: true, accessibilityIdentifier: "retained-first", onEdit: { _ in }),
                    visible: firstVisible, identifier: "retained-first-host", preservesHiddenSize: preserveSize)
                RetainedContentHost(content: NativeTextEditor(value: "second", editEpoch: 0,
                    isEditable: true, accessibilityIdentifier: "retained-second", onEdit: { _ in }),
                    visible: !firstVisible, identifier: "retained-second-host", preservesHiddenSize: preserveSize)
            }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let host = NSHostingView(rootView: pane(true))
        host.frame = .init(x: 0, y: 0, width: 320, height: 240)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func settle() async throws {
            try await host.waitForTestLayout()
        }
        try await settle()
        let editors = descendants(host).compactMap { $0 as? NSTextView }
        let first = try #require(editors.first { $0.string == "first" })
        let second = try #require(editors.first { $0.string == "second" })
        #expect(window.makeFirstResponder(first))
        first.setMarkedText("pinyin", selectedRange: .init(location: 6, length: 0),
                            replacementRange: .init(location: NSNotFound, length: 0))
        host.rootView = pane(true); host.frame.size.width = 360
        try await settle()
        #expect(first.hasMarkedText() && window.firstResponder === first)
        host.rootView = pane(false)
        try await settle()
        #expect(first.isHiddenOrHasHiddenAncestor && !second.isHiddenOrHasHiddenAncestor)
        #expect(window.firstResponder !== first)
        host.rootView = pane(true)
        try await settle()
        #expect(!first.isHiddenOrHasHiddenAncestor && second.isHiddenOrHasHiddenAncestor)
        #expect(descendants(host).contains { $0 === first } && descendants(host).contains { $0 === second })
        #expect(window.firstResponder !== first, "Reopening must not steal text focus")
    }

    @Test func hiddenPageGeometryKeepsEditorAndResynchronizesBeforeShowing() async throws {
        let host = RetainedNativeHostingView(rootView: Color.clear)
        host.sizingOptions = []; host.setInitialVisibility(true)
        let wrapper = RetainedGeometryView(host: host, visible: true)
        wrapper.frame = .init(x: 0, y: 0, width: 320, height: 240)
        let window = NSWindow(contentRect: wrapper.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = wrapper
        defer { window.close() }
        wrapper.layout()
        #expect(host.frame.size == CGSize(width: 320, height: 240))
        let editor = NSTextView(frame: .init(x: 20, y: 20, width: 180, height: 80))
        editor.allowsUndo = true; editor.string = "draft"; host.addSubview(editor)
        #expect(window.makeFirstResponder(editor))
        editor.setSelectedRange(.init(location: 5, length: 0)); editor.insertText(" changed", replacementRange: .init(location: NSNotFound, length: 0))
        #expect(editor.undoManager?.canUndo == true)
        func drain() async { await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } } }
        wrapper.updateVisibility(false)
        #expect(wrapper.hitTest(.init(x: 40, y: 40)) == nil)
        await drain()
        for width in [400.0, 600, 450, 520] {
            wrapper.frame.size = .init(width: width, height: 300)
            wrapper.layout()
            #expect(host.frame.size == CGSize(width: 320, height: 240))
        }
        // The parent can receive its final size after the show request, before
        // the existing deferred native visibility operation is applied.
        wrapper.updateVisibility(true)
        wrapper.frame.size = .init(width: 560, height: 340)
        await drain()
        #expect(!host.isHidden && host.frame.size == CGSize(width: 560, height: 340))
        #expect(editor.superview === host && editor.string == "draft changed")
        #expect(window.firstResponder !== editor, "Showing a retained page must not steal focus")
        #expect(wrapper.hitTest(.init(x: 40, y: 40)) != nil)
        editor.undoManager?.undo(); #expect(editor.string == "draft")
        wrapper.updateVisibility(false); wrapper.updateVisibility(true); wrapper.updateVisibility(false)
        await drain(); #expect(host.isHidden)
        wrapper.updateVisibility(true); host.invalidateVisibility()
        await drain(); #expect(host.isHidden)
        #expect(host.hitTest(.init(x: 40, y: 40)) == nil)
    }

    @Test func edgesAndOcclusionShareGeometryAndBoundedCache() throws {
        let graph = WorkflowExamples.text(), geometry = WorkflowGraphGeometry(graph: graph)
        let wire = graph.connections[0]
        let output = WorkflowPortIdentity(nodeID: wire.sourceNode, port: wire.sourcePort, input: false)
        let input = WorkflowPortIdentity(nodeID: wire.targetNode, port: wire.targetPort, input: true)
        let ports = [output: CGPoint(x: 217, y: 100), input: CGPoint(x: 503, y: 100)]
        let occluder = UUID()
        var frames = [wire.sourceNode: CGRect(x: 0, y: 20, width: 240, height: 160),
                      wire.targetNode: CGRect(x: 480, y: 20, width: 240, height: 160),
                      occluder: CGRect(x: 335, y: 50, width: 50, height: 100)]
        let ends = WorkflowConnectionGeometry.endpoints(for: wire, geometry: geometry, portCenters: ports, nodeFrames: frames)
        #expect(ends.start == ports[output] && ends.end == ports[input])
        let cache = WorkflowConnectionHitCache()
        var hit = cache.path(for: wire, geometry: geometry, portCenters: ports, excluding: [], nodeFrames: frames)
        #expect(hit.cgPath.contains(CGPoint(x: 300, y: 100)))
        #expect(!hit.cgPath.contains(CGPoint(x: 360, y: 100)))
        #expect(!hit.cgPath.contains(CGPoint(x: 220, y: 100)))
        #expect(!WorkflowConnectionGeometry.canShowCut(at: CGPoint(x: 330, y: 100), portCenters: [], controls: Array(frames.values)))
        let first = cache.builds
        frames[UUID()] = CGRect(x: 10_000, y: 10_000, width: 240, height: 200)
        for _ in 0..<36 { _ = cache.path(for: wire, geometry: geometry, portCenters: ports, excluding: [], nodeFrames: frames) }
        #expect(cache.builds == first)
        frames[occluder] = CGRect(x: 335, y: 250, width: 50, height: 100)
        hit = cache.path(for: wire, geometry: geometry, portCenters: ports, excluding: [], nodeFrames: frames)
        #expect(cache.builds == first + 1 && hit.cgPath.contains(CGPoint(x: 360, y: 100)))
        let view = WorkflowConnectionHitView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        view.updateGeometry(path: hit.cgPath, midpoint: CGPoint(x: 360, y: 100), cutAvailable: true)
        view.canDisconnect = true; view.updateHover(at: CGPoint(x: 350, y: 100))
        #expect(view.hovering)
        frames[occluder] = CGRect(x: 335, y: 50, width: 50, height: 100)
        hit = cache.path(for: wire, geometry: geometry, portCenters: ports, excluding: [], nodeFrames: frames)
        view.updateGeometry(path: hit.cgPath, midpoint: CGPoint(x: 360, y: 100), cutAvailable: false)
        #expect(!view.hovering && view.hitTest(CGPoint(x: 360, y: 100)) == nil)
        print("R16_WIRE nearby invalidation builds=\(cache.builds), unchanged36=0")
    }

}



// DUI-A01/A02: production state and summaries, with no windows or inference.

// D-RENDERING-WORKSPACE-01: real service owners, isolated stores, no model submit.
@MainActor struct RenderingWorkspaceFixture {
    let root:URL, suite:String, settings:UserDefaults, owner:ProjectSession
    let store:ProjectStore, controller:WorkflowController, manifest:ProjectManifest
    let engine: WorkspaceNoInference
    static func make(textBackendID: String? = nil) async throws -> Self {
        let root=URL(fileURLWithPath:ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("render-workspace-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let suite="D.RenderingWorkspace."+UUID().uuidString
        let settings=try #require(UserDefaults(suiteName:suite))
        let engine = WorkspaceNoInference()
        let owner=ProjectSession(sessionFactory:{ _ in WorkbenchSession(engine:engine,backendID:"never",status:{ .init(activeRunID:nil,phase:nil,queuedRunIDs:[]) },shutdown:{},cleanup:{},validateModel:{ _ in },textBackendID:textBackendID) },settings:settings)
        await owner.createProject(at:root.appendingPathComponent("Fixture.dproject"));await owner.openWorkflow()
        return Self(root:root,suite:suite,settings:settings,owner:owner,store:try #require(owner.currentStore),controller:try #require(owner.workflow),manifest:try #require(owner.manifest),engine:engine)
    }
    func runtimeValueGraph() throws -> WorkflowGraph {
        controller.addBlankGraph(name: "Same")
        controller.addNode(operationID: "d.value.input")
        let node = try #require(controller.graph?.nodes.last)
        controller.setDataConfiguration(nodeID: node.id, value: .init(value: .text("用户原文 {seed} 🙂")))
        return try #require(controller.graph)
    }
    func close() async throws { _ = await owner.requestClose();settings.removePersistentDomain(forName:suite);try FileManager.default.removeItem(at:root) }
    func target(_ reference:WorkflowAssetReference)->WorkflowViewerTarget { .init(title:"Same human title",subtitle:"isolated",value:.asset(reference)) }
    func viewer(_ target:WorkflowViewerTarget)->WorkflowViewerSession { .init(owner:owner,store:store,projectID:manifest.id,instanceID:manifest.effectiveInstanceID,target:target) }
}


extension WorkflowWorkspacePresentationTests {
    @Test(arguments:[false,true]) func operationTreeRetainsEveryExactExecutableLeaf(models:Bool) throws {
        let entries=SharedLibraryProjection.entries(models:[],readiness:[:],tools:[],projects:[],language:nil).filter {
            models ? [.model,.component].contains($0.item.kind):[.program,.tool].contains($0.item.kind)
        }
        let tree=WorkflowOperationTree.make(entries,models:models,language:nil)
        func leaves(_ nodes:[WorkflowOperationTree])->[SharedLibraryBrowserEntry] { nodes.flatMap { $0.entry.map { [$0] } ?? leaves($0.children ?? []) } }
        let flat=leaves(tree)
        #expect(!flat.isEmpty && Set(flat.map(\.id)) == Set(entries.map(\.id)) && flat.count == entries.count)
        for entry in flat { #expect(entries.first { $0.id == entry.id } == entry) }
    }
}







@MainActor final class WorkspaceCanvasDropInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingDestinationWindow: NSWindow?
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint { draggingLocation }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    init(bytes: Data, key: String, window: NSWindow, point: CGPoint) {
        draggingDestinationWindow = window; draggingLocation = point; super.init()
        let item = NSPasteboardItem()
        item.setData(bytes, forType: .init("org.d-workbench.canvas-item")); item.setString(key, forType: .string)
        draggingPasteboard.writeObjects([item])
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
        classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        for (index, value) in (draggingPasteboard.readObjects(forClasses: classArray, options: searchOptions) ?? []).enumerated() {
            guard let writer = value as? NSPasteboardWriting else { continue }
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(.init(origin: draggingLocation, size: .init(width: 30, height: 30)), contents: nil)
            var stop: ObjCBool = false; block(item, index, &stop); if stop.boolValue { break }
        }
    }
}

extension WorkflowWorkspacePresentationTests {
    @Test func chatHeadersUseTheCatalogForKnownModelsAndLocalizedUnknownForOthers() throws {
        for operation in [WorkflowModelRoutes.qwen35, "d.model.language"] {
            let entries = SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil)
            let choices = entries.compactMap { entry -> WorkflowModelChoice? in
                guard case .operation(let op, let id?) = entry.selection, op == operation else { return nil }
                return WorkflowModelRoutes.draftChoice(operationID: op, modelID: id)
            }
            let choice = try #require(choices.first)
            let known = WorkbenchModelCard.chatModelName(operationID: operation, modelID: choice.id, choices: [], language: nil)
            #expect(known.contains("Qwen"))
            #expect(!known.contains("text:"))
        }
        #expect(WorkbenchModelCard.chatModelName(operationID: WorkflowModelRoutes.qwen35,
                modelID: "text:unknown", choices: [], language: nil) == workflowText(nil, "chat.model.unrecognized"))
    }

    @Test func catalogDraftsRetainNamesAndExactRoutesWithoutRegistration() async throws {
        let f = try await RenderingWorkspaceFixture.make()
        let entries = SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil)
        for entry in entries {
            guard case .operation(let operation, let identity?) = entry.selection else { continue }
            let choice = try #require(WorkflowModelRoutes.draftChoice(operationID: operation, modelID: identity))
            let definition = try #require(f.controller.registry.operation(operation)?.definition)
            #expect(WorkbenchModelCard.selectedName(definition: definition, modelID: identity,
                choices: [], language: nil) == (ModelDescriptors.descriptor(for: choice).map { ModelNodeUILocalization.display($0, language: nil).title } ?? choice.displayName))
            #expect(WorkbenchModelCard.selectedName(definition: definition, modelID: identity + "unknown",
                choices: [], language: nil) == nil)
            let noModel = try #require(f.controller.registry.operation("d.text.input")?.definition)
            #expect(WorkbenchModelCard.selectedName(definition: noModel, modelID: identity,
                choices: [], language: nil) == nil)
            #expect(choice.kind == f.controller.registry.operation(operation)?.definition.modelKind)
            #expect(SharedLibraryBrowserLogic.insertionIssue(for: entry, controller: f.controller, language: nil) == nil)
            #expect(WorkflowModelRoutes.draftChoice(operationID: "d.text.input", modelID: identity) == nil)
            if choice.kind == .text {
                if operation == WorkflowModelRoutes.qwen35 {
                    #expect(WorkflowModelRoutes.draftChoice(operationID: "d.model.language", modelID: identity)?.id == identity)
                }
                let wrongRoute = operation == WorkflowModelRoutes.qwen35 ? WorkflowModelRoutes.qwen38 : WorkflowModelRoutes.qwen35
                #expect(WorkflowModelRoutes.draftChoice(operationID: wrongRoute, modelID: identity) == nil)
            }
            #expect(WorkflowModelRoutes.draftChoice(operationID: operation, modelID: identity + "unknown") == nil)
            let node = WorkflowNode(operationID: operation, title: "Draft", parameters: ["modelID": .text(identity)])
            let presented = WorkflowNodeIdentity.resolve(node: node, definition: f.controller.registry.operation(operation)?.definition,
                modelChoices: [], assets: [], tools: [], language: nil)
            #expect(presented.detail?.contains(choice.displayName) == true)
        }
        let submissions = await f.engine.submissions
        #expect(f.controller.modelChoices.isEmpty && submissions == 0)
        try await f.close()
    }
    @Test func unpreparedDraftPersistsIdentityAndStillCannotSubmitInference() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let identity = "image:ef52ee019fd1d0e75ae4deb40476ba65989716d7"
        c.addNode(operationID: "d.image.generate", modelID: identity, x: -40, y: 70)
        let node = try #require(c.graph?.nodes.last)
        #expect(c.modelSelectionTarget(nodeID: UUID()) == nil)
        #expect(c.modelSelectionTarget(nodeID: node.id)?.previousIdentity == identity)
        c.setParameter(nodeID: node.id, key: "promptText", value: .text("Tiny fixture, must never infer"))
        try await c.saveExplicitEdits()
        let graphID = try #require(c.graph?.id)
        _ = await f.owner.requestClose(); await f.owner.openProject(at: f.store.rootURL); await f.owner.openWorkflow()
        let reopened = try #require(f.owner.workflow)
        let stored = try #require(reopened.graphs.first { $0.id == graphID }?.nodes.first { $0.id == node.id })
        #expect(stored.parameters["modelID"] == .text(identity))
        #expect(reopened.modelChoices.isEmpty)
        await reopened.run(target: node.id, only: false)
        #expect((await f.engine.submissions) == 0)
        #expect(reopened.errorMessage != nil || reopened.runs.contains { $0.status == .failed })
        try await f.close()
    }
    @Test func defaultModelPresentationUsesCurrentDefaultWithoutWritingIt() throws {
        let definition = try #require(WorkflowRegistry.standard.operation("d.image.generate")?.definition)
        let node = definition.makeNode()
        #expect(WorkflowNodeIdentity.modelIdentity(node: node, definition: definition, defaults: ["image": "image:default"]) == "image:default")
        #expect(WorkflowNodeIdentity.modelIdentity(node: node, definition: definition, defaults: [:]) == nil)
        var explicit = node; explicit.parameters["modelID"] = .text("image:explicit")
        #expect(WorkflowNodeIdentity.modelIdentity(node: explicit, definition: definition, defaults: ["image": "image:default"]) == "image:explicit")
        #expect(node.parameters["modelID"]?.string == "")
    }
}

extension WorkflowWorkspacePresentationTests {
    @Test func legacyCallAndAmbiguousSavedVersionNeverNavigateToOtherBytes() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let published = try await f.store.publishWorkflowAsset(data: Data("original".utf8), mediaType: "text/plain", name: "Same", operationID: "d.text.input")
        let node = WorkflowNode(operationID: "d.text.input", title: "Same", parameters: ["text": .text("original")])
        let graph = WorkflowGraph(name: "Legacy", nodes: [node])
        let step = WorkflowStepRun(node: node, signature: "historical", outputs: ["output": .asset(published.record.reference)], status: .completed)
        let run = WorkflowRun(graph: graph, targetNodeID: node.id, steps: [step], status: .completed)
        let archive = try #require(try await f.store.workflowState().archive)
        _ = try await f.store.saveWorkflow(graphs: [graph], runs: [run], expectedRevision: archive.revision)
        await c.load()
        let call = WorkflowCallReference(address: .init(runID: run.id, path: []), stepID: step.id)
        let scope = WorkflowLibraryContext(controller: c, source: .call(call), name: "Same")
        let occurrence = SharedLibraryAssetOccurrence(runID: run.id, nodeID: node.id, stepID: step.id, address: nil)
        let snapshot = ProjectAssetMetadataSnapshot(project: f.manifest, asset: published.asset, record: published.record, job: nil, occurrences: [occurrence], sourceIssue: nil)
        var saved = SharedLibraryBrowserEntry(item: .init(key: "saved", title: "Same", kind: .asset, assetFacts: snapshot.facts), selection: .unavailable("fixture"))
        saved.metadataSnapshot = snapshot
        #expect(scope.isCurrent(in: c) && scope.includes(saved))
        let indexing = ProjectAssetMetadataSnapshot(project: f.manifest, asset: published.asset, record: published.record, job: nil, occurrences: [], sourceIssue: nil)
        let pending = WorkflowLibraryValue.entries(c, language: nil, excludingSaved: [published.record.reference], indexedSaved: [indexing])
        #expect(pending.count == 1 && pending.first?.runtimeValue?.reference == published.record.reference)
        #expect(WorkflowLibraryValue.entries(c, language: nil, excludingSaved: [published.record.reference], indexedSaved: [snapshot]).isEmpty)
        let ambiguous = ProjectAssetMetadataSnapshot(project: f.manifest, asset: published.asset, record: nil, job: nil, occurrences: [occurrence], sourceIssue: "multiple versions")
        saved.metadataSnapshot = ambiguous
        #expect(!scope.includes(saved))
        let retained = WorkflowLibraryValue.entries(c, language: nil, excludingSaved: [published.record.reference], indexedSaved: [ambiguous])
        #expect(retained.count == 1 && retained[0].runtimeValue?.reference == published.record.reference)
        #expect(scope.includes(retained[0]))
        let wrongStep = WorkflowLibraryContext(controller: c, source: .call(.init(address: call.address, stepID: UUID())), name: "Same")
        #expect(!wrongStep.isCurrent(in: c) && !wrongStep.includes(retained[0]))
        try await f.close()
    }

}






extension WorkflowWorkspacePresentationTests {
    @Test func containerIssueKeysResolveInBothLanguagesAndLegacyDiagnosticsSurvive() throws {
        let keys = ["ruleBusy", "ruleTarget", "ruleSave", "sourceUnavailable", "sourceUnsettled",
            "selectionUnavailable", "targetChanged", "inputType", "invalidSources", "collectionLimit",
            "collectionSavePending", "collectionClassifyPending", "collectionAckPending", "dropSavePending",
            "decisionSavePending", "busy", "alreadyCommitted", "operationUnavailable", "actionFailed"].map { "container.issue." + $0 }
            + ["container.importedTargetChanged", "chat.issue.sessionIdentity"]
        #expect(keys.count >= 20)
        for locale in ["zh-Hans", "en"] {
            let settings = UserDefaults(suiteName: "D.issue.fixture." + UUID().uuidString)!
            let language = UILanguageStore(settings: settings, preferredLanguages: [locale]); try language.select(locale)
            for key in keys { #expect(language.text(key, fallback: "MISSING") != "MISSING") }
        }
        let old = try JSONDecoder().decode(DIssue.self, from: Data(#"{"reason":"original diagnostic"}"#.utf8))
        #expect(old.code == nil && old.reason == "original diagnostic")
        let coded = DIssue("raw diagnostic", code: "container.issue.targetChanged")
        #expect(try JSONDecoder().decode(DIssue.self, from: JSONEncoder().encode(coded)) == coded)
    }
}




extension WorkflowWorkspacePresentationTests {
    @Test func containerSubmissionRefreshAcceptsOnlyOtherCallsDrafts() throws {
        let a = try #require(WorkflowRegistry.standard.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let b = try #require(WorkflowRegistry.standard.operation(WorkflowAssetContainer.filterID)).definition.makeNode()
        let graph = WorkflowGraph(nodes: [a, b]), runID = UUID(), project = UUID(), instance = UUID()
        let plan = WorkflowPlan(graphID: graph.id, graphRevision: graph.revision, steps: [.init(node: a, inputs: []), .init(node: b, inputs: [])])
        let records = [a,b].map { node in WorkflowPlanCallRecord(address: .init(runID: runID, path: [.node(node.id)]), step: .init(node: node, signature: "fixture", inputs: ["input": .data(.text("frozen"))], status: .waiting)) }
        var run = WorkflowRun(id: runID, graph: graph, targetNodeID: b.id, status: .waiting)
        run.planCheckpoint = .init(runID: runID, plan: plan, records: records, state: .waiting)
        func snapshot(_ run: WorkflowRun) -> WorkflowContainerSnapshot {
            .init(projectID: project, instanceID: instance, scope: .init(runID: runID, path: [.node(a.id)]), stage: nil, runs: [run])
        }
        let displayed = snapshot(run)
        run.planCheckpoint!.records[1].step.containerSelectionDraft = ["value"]
        let fresh = snapshot(run)
        let admitted = try WorkflowContainerPresentation.submissionSnapshot(displayed: displayed, fresh: fresh)
        #expect(admitted == fresh && admitted.runs[0].planCheckpoint?.records[1].step.containerSelectionDraft == ["value"])
        run.planCheckpoint!.records[0].step.containerSelectionDraft = ["value"]
        #expect(throws: DIssue.self) { try WorkflowContainerPresentation.submissionSnapshot(displayed: displayed, fresh: snapshot(run)) }
        run = fresh.runs[0]; run.planCheckpoint!.records[1].step.inputs["input"] = .data(.text("changed"))
        #expect(throws: DIssue.self) { try WorkflowContainerPresentation.submissionSnapshot(displayed: displayed, fresh: snapshot(run)) }
        let source = WorkflowLibrarySource.runtime(try .init(call: .init(address: records[1].address, stepID: records[1].id), port: "input", value: .data(.text("frozen")), itemID: "value", input: true))
        var own = fresh.runs[0]; own.id = UUID()
        let ownSnapshot = WorkflowContainerSnapshot(projectID: project, instanceID: instance, scope: .init(runID: own.id, path: [.node(a.id)]), stage: nil, runs: [own])
        #expect(ContainerProjectionIdentity.dependencies(snapshot: ownSnapshot, sources: [source], runs: [own, run]).map(\.id) == [own.id, run.id])
        #expect(throws: DIssue.self) { try WorkflowAssetContainer.sourceValues([source], runs: [own, run]) }
    }

    @Test func nativeTypedRecordAndNominalFixtureUsesFormalStore() async throws {
        let requested = ProcessInfo.processInfo.environment["D_NQ_NATIVE_FIXTURE_ROOT"].map { URL(fileURLWithPath: $0) }
        let root = requested ?? URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]!).appendingPathComponent("native-types-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Typed-Record-and-Notes.dproject"), name: "Typed record / nominal notes · synthetic")
        let notes = try WorkflowNoteSequence(clock: .seconds, notes: [.init(id: "note-a", pitch: 60, start: 0, end: 1, velocity: 0.5), .init(id: "note-b", pitch: 64, start: 1, end: 2, velocity: 0.6)], duration: 2).datum()
        let file = root.appendingPathComponent("Fixture.notes.json")
        try JSONEncoder().encode(notes).write(to: file, options: .withoutOverwriting)
        let imported = try await store.importWorkflowFile(at: file)
        #expect(imported.record.reference.kind == .notes)
        var record = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        record.title = "Typed record · synthetic"
        record.dataConfiguration = .init(value: .record(schema: [.init("title", .text), .init("duration", .number(unit: "seconds"))], fields: ["title": .text("原文 preserved 👩🏽‍🎨"), "duration": .number(2, unit: "seconds")]))
        var reference = try #require(WorkflowRegistry.standard.operation("d.asset.reference")).definition.makeNode()
        reference.assetReference = imported.record.reference; reference.title = "Nominal notes · synthetic"
        var recordView = try #require(WorkflowRegistry.standard.operation(WorkflowAssetContainer.previewID)).definition.makeNode()
        recordView.parameters["kind"] = .text("record")
        var notesView = recordView; notesView.id = UUID(); notesView.parameters["kind"] = .text("notes")
        let graphs = [(record,recordView),(reference,notesView)].map { source, viewer in
            WorkflowGraph(name: source.title, nodes: [source,viewer], connections: [.init(sourceNode: source.id, targetNode: viewer.id)], layout: [.init(nodeID: source.id, x: 100, y: 140), .init(nodeID: viewer.id, x: 500, y: 140)])
        }
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: graphs, runs: [], expectedRevision: archive.revision)
        try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive?.graphs == graphs)

        try await cold.close()
        if requested == nil { try FileManager.default.removeItem(at: root) }
    }
}
