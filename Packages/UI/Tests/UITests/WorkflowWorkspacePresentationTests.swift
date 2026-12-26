import AppKit
import DInference
@testable import DWorkbench
import Foundation
import Observation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import UI

private actor WorkspaceNoInference: InferenceEngine {
    private(set) var submissions = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1
        throw WorkflowIssue("Presentation must not submit inference")
    }
}

@MainActor private final class MetadataHostProbeState {
    var starts = 0
    var updates = 0
    var gateHits = 0
}
private struct MetadataHostProbe: NSViewRepresentable {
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

    @Test func savedVideoMissingSelectionDisplaysItsActualFixedRecipeWithoutMutation() throws {
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let definition = try #require(WorkflowRegistry.standard.operation(recipe.operationID)?.definition)
            let field = try #require(definition.fields.first { $0.id == "memoryStrategySelection" })
            var node = definition.makeNode()
            #expect(WorkflowParameterPresentation.value(field, node: node) == .text("automatic"))
            node.parameters["memoryStrategySelection"] = nil
            for stream in [false, true] {
                node.parameters["streamWeights"] = .flag(stream)
                let before = node.parameters
                let request = try recipe.request(node: node, prompt: "same prompt", seed: 42)
                #expect(WorkflowParameterPresentation.value(field, node: node) == .text("fixed"))
                if profile == .h3BF16Full {
                    #expect(request.adapterOptions == .h3(streamWeights: stream))
                } else {
                    #expect(request.adapterOptions == .ltx(streamWeights: stream, spatiotemporalGuidance: 0))
                }
                #expect(node.parameters == before)
            }
            node.parameters["memoryStrategySelection"] = .text("automatic")
            #expect(WorkflowParameterPresentation.value(field, node: node) == .text("automatic"))
        }
    }

    @Test func savedLoadingFieldsKeepLegacyMeaningWhileNewNodesRemainAutomatic() throws {
        let operations = ["d.video.generate", "d.model.language", "d.text.rewrite",
            WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38, WorkflowModelRoutes.ace,
            "d.music.generate", "d.image.generate", WorkflowModelRoutes.fluxDev]
        for operation in operations {
            let definition = try #require(WorkflowRegistry.standard.operation(operation)?.definition)
            let field = try #require(definition.fields.first { $0.id == "loadingStrategy" })
            var node = definition.makeNode()
            #expect(WorkflowParameterPresentation.value(field, node: node) == .text("automatic"))
            node.parameters["loadingStrategy"] = nil
            let before = node.parameters
            let expected = WorkflowModelRoutes.isImage(operation) ? "staged" : "resident"
            #expect(WorkflowParameterPresentation.value(field, node: node) == .text(expected))
            #expect(node.parameters == before)
            node.parameters["loadingStrategy"] = .text("automatic")
            #expect(WorkflowParameterPresentation.value(field, node: node) == .text("automatic"))
            node.parameters["loadingStrategy"] = .text("unknown-preserved-value")
            #expect(WorkflowParameterPresentation.value(field, node: node) == .text("unknown-preserved-value"))
        }
        let field = WorkflowFieldDefinition("loadingStrategy", "custom", .text(multiline: false), .text("custom-default"))
        var custom = try #require(WorkflowRegistry.standard.operation("d.text.input")?.definition).makeNode()
        custom.operationID = "custom.unrelated"
        #expect(WorkflowParameterPresentation.value(field, node: custom) == .text("custom-default"))
    }

    @Test func recordedDatesFollowSelectedInterfaceLanguageWithoutChangingTimestamp() throws {
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let value = Date(timeIntervalSince1970: 1794972900)
        try language.select("en")
        let english = WorkflowHumanPresentation.date(value, language: language)
        #expect(english.contains("Nov"))
        #expect(!english.contains("年"))
        try language.select("zh-Hans")
        let chinese = WorkflowHumanPresentation.date(value, language: language)
        #expect(chinese.contains("年"))
        #expect(english != chinese)
        #expect(value.timeIntervalSince1970 == 1794972900)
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
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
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
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.starts == 1 && state.gateHits > 0)
        let gates = state.gateHits
        host.rootView = view(false); host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        host.rootView = view(true); host.frame.size.width = 340
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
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
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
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
        await results.load(identity: .init(controller: controller, references: [b.record.reference])) { throw WorkflowIssue("Read unavailable", code: "project.failure.systemError", arguments: ["systemCode": "28"]) }
        #expect(results.failure?.reason.contains("Read unavailable") == true && !results.isLoading)
        #expect(results.failure?.code == "project.failure.systemError" && results.failure?.arguments?["systemCode"] == "28")
        let before = await store.snapshot()
        let expected = ProjectAssetEditBaseline(project: before, asset: b.asset)
        try await controller.saveAssetAnnotations(expected: expected, name: nil, note: "Saved by current controller", isFavorite: nil)
        await #expect(throws: WorkflowIssue.self) { try await controller.saveAssetAnnotations(expected: expected, name: nil, note: "Stale draft", isFavorite: nil) }
        controller.deactivateAfterClose()
        await #expect(throws: WorkflowIssue.self) { try await controller.saveAssetAnnotations(expected: expected, name: "Closed writer", note: nil, isFavorite: nil) }
        let saved = try await store.assetMetadataSnapshot(id: b.asset.id)
        #expect(saved.asset.name == b.asset.name && saved.asset.note == "Saved by current controller")
        try await store.close()
    }

    @Test func explicitTargetSurvivesInspectionButInvalidatesDeletionAndGraphChanges() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("workspace-target-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Test.dproject"), name: "Test")
        let runtime = WorkbenchSession(engine: WorkspaceNoInference(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") })
        let controller = WorkflowController(services: services)
        await controller.load(); controller.addExample("text")
        let graph = try #require(controller.graph), a = graph.nodes[0], b = graph.nodes[1]
        let target = WorkflowRunTarget(context: .init(controller), nodeID: a.id)
        let preview = WorkflowRunPreview(controller: controller, nodeID: a.id, only: false,
            lines: try controller.plan(target: a.id, only: false))
        controller.selectedNodeID = b.id
        #expect(target.isCurrent(in: controller) && target.nodeID == a.id)
        #expect(preview.isCurrent(in: controller))
        var edited = b; edited.title = "changed"
        controller.updateNode(edited, in: graph.id)
        #expect(target.isCurrent(in: controller))
        #expect(!preview.isCurrent(in: controller))
        let insertion = try #require(controller.canvasInsertionTarget())
        #expect(controller.deleteNode(id: a.id, target: insertion))
        #expect(!target.isCurrent(in: controller))
        controller.undo(); #expect(target.isCurrent(in: controller))
        controller.addBlankGraph(); #expect(!target.isCurrent(in: controller))
        #expect(controller.runs.isEmpty)
        controller.selectedGraphID = graph.id
        try await controller.saveExplicitEdits()
        let other = WorkflowController(services: services); await other.load()
        other.selectedGraphID = graph.id
        #expect(!target.isCurrent(in: other)) // Same project/IDs, distinct presentation owner.
    }

    @Test func selectionMapsMultipleSingleAndConnectionWithoutInventedTarget() {
        let graph = WorkflowExamples.text()
        let a = graph.nodes[0].id, b = graph.nodes[1].id
        #expect(WorkflowObjectSelection.nodes(in: graph, single: a, multiple: [a, b], connection: nil).count == 2)
        #expect(WorkflowObjectSelection.nodes(in: graph, single: a, multiple: [b], connection: nil).map(\.id) == [b])
        #expect(WorkflowObjectSelection.nodes(in: graph, single: a, multiple: [a, b], connection: UUID()).isEmpty)
        #expect(WorkflowObjectSelection.nodes(in: graph, single: UUID(), multiple: [UUID()], connection: nil).isEmpty)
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

    @Test func realCanvasHostRoutesOccludedPortToTopCardAndKeepsButtonsAndBothDirections() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("workspace-native-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); app.setActivationPolicy(policy) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Native.dproject"), name: "Native")
        let runtime = WorkbenchSession(engine: WorkspaceNoInference(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
        await controller.load(); controller.addExample("text")
        let original = try #require(controller.graph)
        let a = try #require(original.nodes.first { $0.operationID == "d.text.input" })
        let b = try #require(original.nodes.first { $0.operationID == "d.text.rewrite" })
        let top = try #require(original.nodes.last)
        try #require(top.operationID == "d.text.confirm")
        let wire = try #require(original.connections.first { $0.sourceNode == a.id && $0.targetNode == b.id })
        for wire in original.connections { controller.disconnect(wire.id) }
        controller.moveNode(id: a.id, x: 600, y: 450)
        controller.moveNode(id: b.id, x: 900, y: 450)
        let uncoveredPosition = CGPoint(x: 650, y: 690)
        controller.moveNode(id: top.id, x: uncoveredPosition.x, y: uncoveredPosition.y)
        let camera = WorkflowCanvasViewStateStore()
        camera.capture(zoom: 1, rawVisibleCenter: CGPoint(x: 735, y: 560), selectedNodeID: nil,
            for: .init(projectID: controller.projectID, rootGraphID: original.id, bodyPath: [], instanceID: controller.projectInstanceID))
        let host = NSHostingView(rootView: WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .rememberingCanvas(in: camera)
            .testingOverlayState(WorkbenchSidebarState(leading: false, trailing: false)))
        host.frame = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        HostingControlClick.presentKeyWindow(window)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300)); host.layoutSubtreeIfNeeded()
        try #require(window.isKeyWindow)
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func port(_ id: UUID, _ input: Bool, _ name: String) throws -> WorkflowPortDragView {
            let identity = WorkflowPortIdentity(nodeID: id, port: name, input: input)
            return try #require(descendants(host).compactMap { $0 as? WorkflowPortDragView }.first {
                $0.port == identity && $0.window === window && $0.enabled && !$0.isHiddenOrHasHiddenAncestor
            })
        }
        func coverPlate() throws -> WorkflowNodePlateView {
            try #require(descendants(host).compactMap { $0 as? WorkflowNodePlateView }.first { $0.nodeID == top.id })
        }
        func center(_ view: NSView) -> CGPoint {
            view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        func windowHit(_ point: CGPoint) -> NSView? {
            let root = host.superview ?? host
            return root.hitTest(root.superview?.convert(point, from: nil) ?? point)
        }
        func settle() async throws {
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) }
        }
        // Overlay the measured output with the front card's title, a draggable part of the plate.
        let output = try port(a.id, false, wire.sourcePort)
        let plate = try coverPlate()
        try #require(plate.scale == 1)
        let start = center(output)
        try #require(windowHit(start) === output)
        let titlePoint = plate.convert(CGPoint(x: plate.bounds.midX,
            y: WorkbenchDesign.Space.block + WorkflowNodePortLayout.titleHeight / 2), to: nil)
        controller.moveNode(id: top.id, x: uncoveredPosition.x + start.x - titlePoint.x,
            y: uncoveredPosition.y - (start.y - titlePoint.y))
        try await settle()
        let initial = try #require(controller.graph)
        let base = WorkflowGraphGeometry(graph: initial).rawPosition(top.id)
        let covered = center(try port(a.id, false, wire.sourcePort))
        let owner = windowHit(covered)
        try #require((owner as? WorkflowNodePlateView)?.nodeID == top.id,
            "The real window must hit the covering card at the underlying output.")
        try #require(HostingControlClick.send(from: covered,
            to: CGPoint(x: covered.x + 45, y: covered.y - 20), in: window))
        try await settle()
        let moved = try #require(controller.graph)
        try #require(WorkflowGraphGeometry(graph: moved).rawPosition(top.id) == CGPoint(x: base.x + 45, y: base.y + 20))
        try #require(WorkflowGraphGeometry(graph: moved).rawPosition(a.id) == CGPoint(x: 600, y: 450) && moved.connections.isEmpty)
        controller.undo()
        try #require(controller.graph == initial)
        controller.moveNode(id: top.id, x: uncoveredPosition.x, y: uncoveredPosition.y)
        let uncovered = try #require(controller.graph)
        for reverse in [false, true] {
            try await settle()
            let output = try port(a.id, false, wire.sourcePort), input = try port(b.id, true, wire.targetPort)
            let from = center(reverse ? input : output), to = center(reverse ? output : input)
            try #require(windowHit(from) === (reverse ? input : output))
            try #require(windowHit(to) === (reverse ? output : input))
            try #require(HostingControlClick.send(from: from, to: to, in: window))
            try await settle()
            let graph = try #require(controller.graph)
            try #require(graph.connections.count == 1)
            let added = try #require(graph.connections.first)
            try #require(added.sourceNode == a.id && added.sourcePort == wire.sourcePort
                && added.targetNode == b.id && added.targetPort == wire.targetPort)
            controller.undo()
            try #require(controller.graph == uncovered)
        }
        try await settle()
        // Select the body below the title. The title toggles collapse and the port dots own connections.
        let front = try coverPlate()
        let body = front.convert(CGPoint(x: front.bounds.midX, y: front.bounds.midY), to: nil)
        try #require(windowHit(body) === front)
        try #require(HostingControlClick.send(from: body, to: nil, in: window))
        try await settle()
        try #require(controller.selectedNodeID == top.id && controller.selectedNodeIDs.isSubset(of: [top.id]))
        // Click the actual top card's delete affordance through its native geometry.
        let actions = try #require(HostingControlClick.control("workflow-node-actions-" + top.id.uuidString, in: host))
        let button = try #require(HostingControlClick.button(label: CommonText.deleteNode.text(nil), inside: actions))
        try #require(HostingControlClick.send(to: button, in: host, unitPoint: CGPoint(x: 0.3, y: 0.5)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.graph?.nodes.contains { $0.id == top.id } == false)
        controller.undo()
        #expect(controller.graph?.nodes.contains { $0.id == top.id } == true)
        print("R16_NATIVE_HOST occludedPort=topNodeDrag buttons=delete bothDirections=connected undo=restored")
    }

    @Test func nativeTopPlateAndVisiblePortOwnOnlyTheirUncoveredArea() {
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        let port = WorkflowPortDragView(frame: CGRect(x: 200, y: 80, width: 22, height: 22))
        port.enabled = true; root.addSubview(port)
        #expect(root.hitTest(CGPoint(x: 211, y: 91)) === port)
        let plate = WorkflowNodePlateView(frame: CGRect(x: 190, y: 60, width: 240, height: 150))
        root.addSubview(plate)
        #expect(root.hitTest(CGPoint(x: 211, y: 91)) === plate)
        plate.removeFromSuperview()
        port.visibleAt = { $0.x < 0 }
        #expect(port.hitTest(CGPoint(x: 202, y: 91)) === port)
        #expect(port.hitTest(CGPoint(x: 219, y: 91)) == nil)
    }
}

extension WorkflowWorkspacePresentationTests {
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

    @Test func runOverviewKeepsFinalPortsAndFoldsRawAndIntermediateValues() {
        let first = WorkflowNode(operationID: "d.model.language", title: "Plan")
        let last = WorkflowNode(operationID: "d.model.language", title: "Deliver")
        let graph = WorkflowGraph(nodes: [first, last], connections: [.init(sourceNode: first.id, targetNode: last.id)])
        let step = WorkflowStepRun(node: first, signature: "1", outputs: ["output": .collection([])], status: .completed)
        let end = WorkflowStepRun(node: last, signature: "2", outputs: ["output": .collection([]), "raw": .collection([])], status: .completed)
        let run = WorkflowRun(graph: graph, targetNodeID: last.id, steps: [end, step], status: .completed)
        let all = WorkflowHumanPresentation.outputs(run)
        let finals = WorkflowHumanPresentation.finalOutputs(run, among: all)
        #expect(all.count == 3 && finals.count == 1)
        #expect(finals.first?.call.id == end.id && finals.first?.port == "output")
        var failed = end
        failed.status = .failed
        failed.outputs = ["raw": .collection([])]
        let interrupted = WorkflowRun(graph: graph, targetNodeID: last.id, steps: [step, failed], status: .failed)
        #expect(WorkflowHumanPresentation.finalOutputs(interrupted, among: WorkflowHumanPresentation.outputs(interrupted)).isEmpty)
    }

    @Test func selectedRunAndExactCallNeverFallBackToLatestOrOtherNode() {
        let graph = WorkflowExamples.text(), node = graph.nodes[0]
        let first = WorkflowStepRun(node: node, signature: "first", status: .completed)
        let second = WorkflowStepRun(node: node, signature: "second", status: .completed)
        let run = WorkflowRun(graph: graph, targetNodeID: node.id, steps: [first, second], status: .completed)
        var state = WorkflowWorkspacePanels(); state.selectRun(run.id); state.inspect(node.id)
        #expect(state.record(in: run) == nil) // Multiple calls require an explicit choice.
        let call = WorkflowWorkspacePanels.records(in: run)[0]
        state.selectResult(node: node.id, call: .init(address: call.address, stepID: call.id))
        #expect(state.record(in: run)?.step.signature == "first")
        var other = run; other.id = UUID()
        #expect(state.record(in: other) == nil)
        state.selectRun(other.id)
        #expect(state.call == nil && state.record(in: run) == nil)
        state.nodeID = UUID()
        #expect(state.record(in: other) == nil)
    }
}

extension WorkflowWorkspacePresentationTests {
    @Test func resultTagDraftCannotWriteAfterItsControllerCloses() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("tag-owner-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Test.dproject"), name: "Test")
        let published = try await store.publishWorkflowAsset(data: Data("text".utf8), mediaType: "text/plain", name: "source", operationID: "d.text.input")
        let runtime = WorkbenchSession(engine: WorkspaceNoInference(), backendID: "never", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
        await controller.load()
        let check = WorkflowMetadataTarget.validation(controller: controller, assetID: published.asset.id)
        try check()
        controller.deactivateAfterClose()
        #expect(throws: WorkflowIssue.self) { try check() }
        try await store.close()
    }
}

// DUI-A01/A02: production state and summaries, with no windows or inference.
extension WorkflowWorkspacePresentationTests {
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

    @Test(arguments: ["zh-Hans", "en"])
    func finiteReviewSavedCallSummaryRetainsCompleteScope(languageID: String) throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("call-summary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("library.json")
        let store = try SharedLibraryStore(fileURL: file)
        let scope = SharedLibraryQueryScope(mode: .run, projectID: UUID(), instanceID: UUID(), runID: UUID(), nodeID: UUID(), stepID: UUID())
        let saved = try store.createSavedQuery(name: "one call", query: .init(scope: scope))
        let reopened = try SharedLibraryStore(fileURL: file)
        let query = try #require(reopened.metadata.savedQueries[saved]?.query)
        #expect(query.scope == scope)
        let language = UILanguageStore(preferredLanguages: [languageID])
        try language.select(languageID)
        #expect(language.effectiveLanguageIdentifier == languageID && language.diagnostics.isEmpty)
        let text: (String, String, String) -> String = { metadataText(language, $0, $1, $2) }
        let title = SharedLibraryScopeSummary.title(try #require(query.scope), text: text)
        for id in [scope.projectID, scope.instanceID, scope.runID, scope.nodeID, scope.stepID] {
            #expect(title.contains(try #require(id).uuidString))
        }
        #expect(title.contains(languageID == "en" ? "Call " : "具体调用 "))
        var other = scope; other.stepID = UUID()
        #expect(SharedLibraryScopeSummary.title(other, text: text) != title)
        try reopened.updateSavedQuery(saved, name: "another call", query: .init(scope: other))
        try reopened.undo()
        #expect(reopened.metadata.savedQueries[saved]?.query.scope == scope)
        #expect(SharedLibraryScopeSummary.title(try #require(reopened.metadata.savedQueries[saved]?.query.scope), text: text) == title)
        try reopened.redo()
        #expect(reopened.metadata.savedQueries[saved]?.query.scope == other)
        let dynamic = SharedLibraryScopeSummary.title(.init(mode: .currentProject), text: text)
        // Dynamic saved queries use the metadata.panel.dynamicScope title until a project is chosen.
        #expect(dynamic == (languageID == "en" ? "Current Project Instance When Used" : "使用时的当前项目实例"))
        let project = SharedLibraryScopeSummary.title(.init(mode: .project, projectID: scope.projectID), text: text)
        #expect(project.contains(try #require(scope.projectID).uuidString))
        #expect(!project.contains(try #require(scope.instanceID).uuidString))
        #expect(!project.contains("Call") && !project.contains("具体调用"))
        let facts = SharedLibraryAssetFacts(projectID: try #require(scope.projectID), instanceID: try #require(scope.instanceID),
            registeredAt: Date(), occurrences: [.init(runID: try #require(scope.runID), nodeID: try #require(scope.nodeID), stepID: try #require(scope.stepID))])
        #expect(facts.matches(scope: scope, properties: nil, context: .init()))
        #expect(!facts.matches(scope: other, properties: nil, context: .init()))
    }
}

// D-RENDERING-WORKSPACE-01: real service owners, isolated stores, no model submit.
@MainActor private struct RenderingWorkspaceFixture {
    let root:URL, suite:String, settings:UserDefaults, owner:ProjectSession
    let store:ProjectStore, controller:WorkflowController, manifest:ProjectManifest
    let engine: WorkspaceNoInference
    static func make() async throws -> Self {
        let root=URL(fileURLWithPath:ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("render-workspace-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let suite="D.RenderingWorkspace."+UUID().uuidString
        let settings=try #require(UserDefaults(suiteName:suite))
        let engine = WorkspaceNoInference()
        let owner=ProjectSession(sessionFactory:{ _ in WorkbenchSession(engine:engine,backendID:"never",status:{ .init(activeRunID:nil,phase:nil,queuedRunIDs:[]) },shutdown:{},cleanup:{},validateModel:{ _ in }) },settings:settings)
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
    func close() async throws { await owner.closeProject();settings.removePersistentDomain(forName:suite);try FileManager.default.removeItem(at:root) }
    func target(_ reference:WorkflowAssetReference)->WorkflowViewerTarget { .init(title:"Same human title",subtitle:"isolated",value:.asset(reference)) }
    func viewer(_ target:WorkflowViewerTarget)->WorkflowViewerSession { .init(owner:owner,store:store,projectID:manifest.id,instanceID:manifest.effectiveInstanceID,target:target) }
}

extension WorkflowWorkspacePresentationTests {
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
            await f.owner.closeProject()
            #expect(!f.owner.canEditLibraryMetadata && f.owner.currentStore == nil)
        } else {
            #expect(!WorkbenchChildPanels.isOwner(window) && f.owner.canEditLibraryMetadata)
        }
        let expected = registeredOwner ? "workflow.viewer.sourceUnavailable" : "workflow.viewer.ownerUnavailable"
        let target = WorkflowViewerTarget(title: "Frozen original", subtitle: "", value: .data(.text("unchanged")))
        do {
            try coordinator.open(target, model: model, language: nil, ownerWindow: window)
            Issue.record("Unavailable viewer admission unexpectedly succeeded")
        } catch let issue as WorkflowIssue {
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
        viewer.performViewerCommand { throw WorkflowIssue("exact original diagnostic", code: "workflow.viewer.windowLimit") }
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
        guard case .operation(let operation, let model) = catalog.selection else { throw WorkflowIssue("Missing catalog model") }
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

    @Test func previewRejectsMissingConnectionsAndMissingModelsWithoutStarting() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(name: "Preview")
        c.addNode(operationID: "d.image.resize")
        let resize = try #require(c.graph?.nodes.last?.id)
        c.addNode(operationID: "d.image.generate")
        let image = try #require(c.graph?.nodes.last?.id)
        func check(_ target: UUID) async throws -> WorkflowIssue? {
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

    @Test(arguments:[0,1,2,3]) func workspaceDraftUsesRealBranchesWithoutChangingOwners(mode:Int) async throws {
        let f=try await RenderingWorkspaceFixture.make(), c=f.controller
        c.addExample("template")
        let graph=try #require(c.graph),target=graph.nodes[2].id
        try await c.saveExplicitEdits()
        let before=await f.store.snapshot(),runs=c.runs,graphs=c.graphs,undo=c.canUndo
        let draft=try WorkflowWorkspaceRunDraft(controller:c,target:target,mode:mode)
        let expected:Set<UUID> = mode == 0 ? Set(graph.nodes.prefix(3).map(\.id)) : mode == 1 ? [target] : mode == 2 ? [target,graph.nodes[3].id] : [graph.nodes[3].id]
        #expect(await c.previewIssue(in: draft.slice, allowReuse: mode == 0) == nil)
        #expect(Set(draft.slice.plan.steps.map(\.id)) == expected)
        #expect(draft.slice.boundaries.count == [0,2,2,1][mode])
        #expect(expected.isSubset(of:Set(draft.marks.keys)))
        for id in expected {
            #expect(draft.marks(batch: true)[id]?.kind == .recompute)
            #expect(draft.marks(batch: false)[id]?.kind == (mode == 0 ? .mayReuse : .recompute))
        }
        for boundary in draft.slice.boundaries {
            #expect(draft.marks[boundary.sourceNodeID]?.kind == .historicalInput)
        }
        if mode == 0 {
            let layers=WorkflowWorkspaceRunDraft.layers(draft.slice.plan)
            #expect(layers.count == 2 && Set(layers[0].map(\.id)) == Set(graph.nodes.prefix(2).map(\.id)))
        }
        c.selectedNodeID=graph.nodes[0].id
        #expect(draft.isCurrent(in:c))
        #expect(c.runs == runs && c.graphs == graphs && c.canUndo == undo)
        #expect((await f.store.snapshot()).revision == before.revision)
        var node=graph.nodes[0];node.parameters["text"] = .text("changed")
        c.updateNode(node,in:graph.id)
        #expect(!draft.isCurrent(in:c))
        c.undo();#expect(c.graph == graph)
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
            return f.controller.callRecords(runID: runtime.call.address.runID).first { $0.id == runtime.call.stepID && $0.address == runtime.call.address }?.step.status == .waiting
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
                if fail { throw WorkflowIssue("late A failure") }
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
        await f.owner.closeProject()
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

    @Test(arguments:[0.25,1.0,4.0,-1.0,4.1]) func canvasSpeedColdPreferenceAndInvalidProtection(speed:Double) throws {
        let suite="D.CanvasSpeed."+UUID().uuidString,settings=try #require(UserDefaults(suiteName:suite))
        defer { settings.removePersistentDomain(forName:suite) }
        let state=ChatDisplayPreferencesState(settings:settings)
        var p=state.preferences;p.canvasNavigation = .init(wheelSpeed:speed)
        let valid=(0.25...4).contains(speed)
        #expect(state.update(p) == valid)
        let cold=ChatDisplayPreferencesState(settings:settings)
        let actual=Double(cold.preferences.canvasNavigation?.resolvedSpeed ?? 1)
        let expectedSpeed=valid ? speed:1
        #expect(actual == expectedSpeed)
        if !valid {
            let corrupt=try JSONEncoder().encode(p)
            settings.set(corrupt,forKey:ChatDisplayPreferences.storageKey)
            let invalid=ChatDisplayPreferencesState(settings:settings)
            #expect(invalid.hasInvalidStoredRecord && !invalid.update(ChatDisplayPreferences()))
            #expect(settings.data(forKey:ChatDisplayPreferences.storageKey) == corrupt)
            invalid.reset();#expect(!invalid.hasInvalidStoredRecord && invalid.preferences.canvasNavigation == nil)
        }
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


extension WorkflowWorkspacePresentationTests {
    @Test(arguments:[false,true]) func viewerRejectsLateReadAfterSameProjectReopen(fail:Bool) async throws {
        let f=try await RenderingWorkspaceFixture.make()
        let asset=try await f.store.publishWorkflowAsset(data:Data("fixed original".utf8),mediaType:"text/plain",name:"same",operationID:"d.text.input")
        var waiting:CheckedContinuation<Void,Never>?
        let old=WorkflowViewerSession(owner:f.owner,store:f.store,projectID:f.manifest.id,instanceID:f.manifest.effectiveInstanceID,target:f.target(asset.record.reference),readText:{ ref in
            let bytes=try await f.store.workflowText(ref)
            await withCheckedContinuation { waiting=$0 }
            if fail { throw WorkflowIssue("old reader failure") }
            return bytes
        })
        let read=try #require(old.load())
        for _ in 0..<100 where waiting == nil { try await Task.sleep(for:.milliseconds(5)) }
        let release=try #require(waiting)
        await f.owner.closeProject();await f.owner.openProject(at:f.root.appendingPathComponent("Fixture.dproject"));await f.owner.openWorkflow()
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
        for _ in 0..<40 { host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(10)) }
        #expect(editor() == nil) // Review drafts belong to the activity task form, never the read-only Viewer.
        let coordinator=WorkflowViewerCoordinator()
        let second=f.viewer(.init(title:"independent",subtitle:"",value:av));await second.load()?.value
        let secondGeneration=second.generation
        coordinator.navigate(.init(title:"B",subtitle:"",value:bv,call:.init(address:b.address,stepID:b.id),port:b.step.outputs.keys.sorted().first),in:viewer)
        for _ in 0..<40 { host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(10)) }
        #expect(editor() == nil)
        #expect(viewer.exactRecord?.id == b.id && second.generation == secondGeneration && second.target.title == "independent")
        #expect(c.runs.flatMap { WorkflowWorkspacePanels.records(in:$0) }.first { $0.id == a.id }?.step.reviewTextDraft == "draft A")
        viewer.suspend();second.suspend();host.removeFromSuperview();try await f.close()
    }
}


extension WorkflowWorkspacePresentationTests {
    @Test func actualWorkspaceIntentChangeInvalidatesPlanWhileInspectingDoesNot() async throws {
        let f=try await RenderingWorkspaceFixture.make(),c=f.controller;c.addExample("template")
        let graph=try #require(c.graph),a=graph.nodes[2].id,b=graph.nodes[3].id
        var controls:WorkflowCanvasUpdateProbe.Workspace?
        WorkflowCanvasUpdateProbe.workspace={controls=$0}
        defer { WorkflowCanvasUpdateProbe.workspace=nil }
        let host=NSHostingView(rootView:WorkflowCanvasView(controller:c,onTextModel:{},onImageModel:{},onImport:{_ in},onDestination:{},onPublishText:{},onReturnText:{_ in}));host.frame=CGRect(x:0,y:0,width:1200,height:800)
        func settle() async throws { for _ in 0..<8 { host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(10)) } }
        try await settle();try #require(controls).open(a,0);try await settle()
        #expect(controls?.draftTarget == a)
        c.selectedNodeID=b;try await settle();#expect(controls?.draftTarget == a)
        try #require(controls).target(b);try await settle();#expect(controls?.draftTarget == nil)
        try #require(controls).open(a,0);try await settle();try #require(controls).range(1);try await settle()
        #expect(controls?.draftTarget == nil && c.graph == graph && c.runs.isEmpty)
        host.removeFromSuperview();try await f.close()
    }
}

extension WorkflowWorkspacePresentationTests {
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
}

extension WorkflowWorkspacePresentationTests {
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
            guard case .operation(_, let id) = entry.selection else { throw WorkflowIssue("Missing model") }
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
        host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(80)); host.layoutSubtreeIfNeeded()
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
        try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
        #expect(delivered.count == 1)
        #expect(delivered.first?.0 == (try WorkflowCanvasTransfer.decode(bytes)))
        #expect(c.graph?.nodes.count == original.nodes.count + 1)
        #expect(c.graph?.id == original.id)
        c.undo(); #expect(c.graph == original)
        try await f.close()
    }
}

@MainActor private final class WorkspaceCanvasDropInfo: NSObject, NSDraggingInfo {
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
                choices: [], language: nil) == (SharedLibraryProjection.descriptor(for: choice).map { ModelNodeUILocalization.display($0, language: nil).title } ?? choice.displayName))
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
        await f.owner.closeProject(); await f.owner.openProject(at: f.store.rootURL); await f.owner.openWorkflow()
        let reopened = try #require(f.owner.workflow)
        let stored = try #require(reopened.graphs.first { $0.id == graphID }?.nodes.first { $0.id == node.id })
        #expect(stored.parameters["modelID"] == .text(identity))
        #expect(reopened.modelChoices.isEmpty)
        await reopened.run(target: node.id, only: false)
        #expect((await f.engine.submissions) == 0)
        #expect(reopened.errorMessage != nil || reopened.runs.contains { $0.status == .failed })
        try await f.close()
    }
    @Test func inspectorHeadingCardAndFieldShareSelectionWithoutEditingTheNode() throws {
        let definition = try #require(WorkflowRegistry.standard.operation("d.image.generate")?.definition)
        let node = definition.makeNode()
        let choice = WorkflowModelChoice(id: "image:fixture", kind: .image, displayName: "Fixture")
        let file = ModelID()
        let selected = WorkflowModelResolution.resolve(manual: "", project: nil, quick: choice.id,
            compatible: [choice.id], installations: [choice.id: [file]], selected: [:], unavailable: [])
        let model = WorkflowInspectorModel(node: node, selection: selected)
        let card = try #require(WorkbenchModelCard.selectedName(definition: definition, modelID: model.identity,
                                                               choices: [choice], language: nil))
        #expect(model.automatic && model.headingNode.parameters["modelID"] == .text(choice.id))
        let field = model.fieldName(definition: definition, choices: [choice], language: nil)
        #expect(field.contains(card) && field.contains(workflowText(nil, "memory.automatic")))
        #expect(node.parameters["modelID"] == .text("") && node.selectedFromDefault == nil)

        let duplicate = WorkflowModelResolution.resolve(manual: "", project: nil, quick: nil,
            compatible: [choice.id], installations: [choice.id: [file, ModelID()]], selected: [:], unavailable: [])
        let blocked = WorkflowInspectorModel(node: node, selection: duplicate)
        #expect(!blocked.automatic && blocked.identity == nil && blocked.headingNode == node)
        #expect(blocked.selection?.blockerCode == "modelManagement.multipleFiles")
        var fixed = node
        fixed.parameters["modelID"] = .text(choice.id)
        let retired = WorkflowModelResolution.resolve(manual: choice.id, project: "image:other", quick: nil,
            compatible: ["image:other"], installations: ["image:other": [file]], selected: [:], unavailable: [])
        let manual = WorkflowInspectorModel(node: fixed, selection: retired)
        #expect(!manual.automatic && manual.identity == choice.id && manual.headingNode == fixed)
        #expect(manual.fieldName(definition: definition, choices: [choice], language: nil) == card)
        #expect(manual.fieldName(definition: definition, choices: [], language: nil)
            == consistencyText(nil, "copy.boundModelUnavailable"))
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
        await f.owner.closeProject()
        #expect(!location.isCurrent(in: c))
        try await f.close()
    }

    @Test func exactResultNavigationAndRuntimeAnnotationsKeepFrozenStateAndSearch() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        let graph = try f.runtimeValueGraph()
        await c.run(target: graph.nodes[0].id, only: false)
        let runs = c.runs, manifest = await f.store.snapshot(), selected = c.selectedNodeID, undo = c.canUndo
        let libraryURL = f.root.appendingPathComponent("annotation-library.json")
        let library = try SharedLibraryStore(fileURL: libraryURL)
        let entries = WorkflowLibraryValue.entries(c, language: nil, library: library)
        let entry = try #require(entries.first { $0.runtimeValue?.annotationIdentity != nil })
        let value = try #require(entry.runtimeValue), identity = try #require(value.annotationIdentity)
        let context = WorkflowLibraryContext(controller: c, source: .call(value.call), name: "Same human name")
        #expect(context.isCurrent(in: c) && context.includes(entry))
        let otherCall = WorkflowCallReference(address: .init(runID: value.call.address.runID, path: value.call.address.path + [.iteration(4)]), stepID: value.call.stepID)
        let wrong = WorkflowLibraryContext(controller: c, source: .call(otherCall), name: "Same human name")
        #expect(!wrong.isCurrent(in: c) && !wrong.includes(entry))
        let run = WorkflowLibraryContext(controller: c, source: .run(value.call.address.runID), name: "Run")
        #expect(run.isCurrent(in: c) && entries.filter(run.includes).count >= entries.filter(context.includes).count)
        let missing = WorkflowLibraryContext(controller: c, source: .run(UUID()), name: "Run")
        #expect(!missing.isCurrent(in: c) && entries.filter(missing.includes).isEmpty)
        let state = SharedLibraryBrowserState(query: .init(text: "old search"), scope: .all, selectedKeys: [entry.id], focusedKey: entry.id)
        state.draftText = "unsubmitted composition"; state.operationPath = ["private"]
        _ = try SharedLibraryBrowserLogic.visibleEntries(entries.filter(context.includes), store: library, query: state.query, scope: state.scope)
        #expect(state.query.text == "old search" && state.draftText == "unsubmitted composition" && state.operationPath == ["private"] && state.focusedKey == entry.id)
        let annotation = WorkflowValueAnnotation(name: "精确结果🙂", note: "说明 {run}", favorite: true)
        try value.saveAnnotation(in: c, library: library, expected: nil, value: annotation)
        let tags = try library.createTags(["私人标签"])
        try library.editOrganizationTags(expected: .init(keys: [identity.storageKey], metadata: library.metadata), add: Set(tags))
        let refreshed = WorkflowLibraryValue.entries(c, language: nil, library: library)
        let annotated = try #require(refreshed.first { $0.item.key == identity.storageKey })
        #expect(annotated.item.title == annotation.name && annotated.item.assetFacts?.favorite == true && annotated.item.assetFacts?.note == annotation.note)
        #expect(SharedLibraryBrowserLogic.tagEditEntries([annotated.id], in: refreshed).count == 1)
        #expect(!SharedLibraryBrowserLogic.allows(.add, entry: annotated))
        #expect(try SharedLibraryStore(fileURL: libraryURL).metadata.runtimeAnnotations[identity.storageKey] == annotation)
        #expect(!library.metadata.importedLegacyKeys.contains(identity.storageKey))
        let wrongValue = WorkflowLibraryValue(projectID: value.projectID, instanceID: value.instanceID, call: otherCall, port: value.port, value: value.value, createdAt: value.createdAt)
        #expect(throws: SharedLibraryError.staleAnnotation) { try wrongValue.saveAnnotation(in: c, library: library, expected: nil, value: annotation) }
        #expect(c.runs == runs && c.selectedNodeID == selected && c.canUndo == undo)
        #expect(await f.store.snapshot() == manifest)
        await f.owner.closeProject()
        #expect(!context.isCurrent(in: c))
        #expect(throws: SharedLibraryError.staleAnnotation) { try value.saveAnnotation(in: c, library: library, expected: annotation, value: .init(name: "late")) }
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
        for _ in 0..<1000 where release == nil { try await Task.sleep(for: .milliseconds(1)) }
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
        await c.processCollectionRequests { _ in throw WorkflowIssue("controlled classification failure") }
        // The collection receipt carries the stable presentation cause, not the Swift type name.
        #expect(failed.status(in: c) == .failed(.init("controlled classification failure", code: "container.issue.collectionClassifyPending", arguments: ["causeCode": "workflow.stepStatus.failed"])))
        #expect(feedback.status(in: c) == .completed)
        #expect(await f.engine.submissions == 0)
        try await other.close(); try await f.close()
        #expect(feedback.status(in: c) == .obsolete)
    }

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
        await f.owner.closeProject() // Simulate an owner becoming unavailable outside the normal gated UI.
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
        for _ in 0..<100 where waiting == nil { try await Task.sleep(for: .milliseconds(5)) }
        let release = try #require(waiting)
        viewer.suspend()
        release.resume(throwing: SharedLibraryError.externalChange)
        await #expect(throws: SharedLibraryError.externalChange) { try await save.value }
        #expect(viewer.editingAnnotations && model.hasPendingEditor && viewer.metadata?.asset.name == "Original")
        #expect(try await f.store.workflowText(published.record.reference) == "immutable")
        viewer.endAnnotationEditing(); viewer.stop(); try await f.close()
    }
}

extension WorkflowWorkspacePresentationTests {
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
}

extension WorkflowWorkspacePresentationTests {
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
        host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120)); host.layoutSubtreeIfNeeded()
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
        for _ in 0..<50 where c.graph?.nodes.count == original.nodes.count { try await Task.sleep(for: .milliseconds(20)) }
        let after = try #require(c.graph)
        #expect(c.errorMessage == nil)
        #expect(after.nodes.count == original.nodes.count + 1 && after.connections.count == original.connections.count + 1)
        #expect(after.connections.contains { $0.targetNode == model.id && $0.targetPort == "input" })
        c.undo(); #expect(c.graph == original)
        #expect((await f.engine.submissions) == 0)
        try await f.close()
    }
}

extension WorkflowWorkspacePresentationTests {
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
        try await Task.sleep(for: .milliseconds(100))
        #expect(preview.value != nil && preview.feedback == nil, "An operation drag must not advertise an asset connection")
    }
}

extension WorkflowWorkspacePresentationTests {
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
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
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
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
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
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
        #expect(saves == 1)
        c.addBlankGraph(name: "Different exact graph")
        release.resume()
        try await task.value
        #expect(!draft.dirty && draft.saved && draft.failure == nil && c.graph?.nodes.isEmpty == true)
        #expect(c.runs.isEmpty && c.collectionRequests.isEmpty)
        try await f.close()
    }
}


extension WorkflowWorkspacePresentationTests {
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
        c.moveNode(id: node.id, x: 90, y: 120); c.addBlankGraph(name: "Other")
        let other = c.graph
        #expect(draft.dirty && !draft.allowsDiscard)
        try await draft.save()
        #expect(!draft.dirty && saves == 2 && c.graph == other)
        #expect(c.graphs.first(where: { $0.id == original })?.nodes.first?.collectionRule == appliedRule)
        #expect(c.runs.isEmpty && c.collectionRequests.isEmpty)
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }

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
        let old = try JSONDecoder().decode(WorkflowIssue.self, from: Data(#"{"reason":"original diagnostic"}"#.utf8))
        #expect(old.code == nil && old.reason == "original diagnostic")
        let coded = WorkflowIssue("raw diagnostic", code: "container.issue.targetChanged")
        #expect(try JSONDecoder().decode(WorkflowIssue.self, from: JSONEncoder().encode(coded)) == coded)
    }
}


extension WorkflowWorkspacePresentationTests {
    @Test func containerProjectionIgnoresUnrelatedLayoutChanges() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph()
        for _ in 0..<8 {
            c.addNode(operationID: WorkflowAssetContainer.previewID)
            let id = try #require(c.graph?.nodes.last?.id)
            c.setDataConfiguration(nodeID: id, value: .init(value: .text(String(repeating: "container text ", count: 256))))
        }
        let nodes = try #require(c.graph?.nodes)
        var calls: [UUID: Int] = [:], seconds = 0.0
        WorkflowCanvasUpdateProbe.containerProjection = { id, duration in calls[id, default: 0] += 1; seconds += duration }
        defer { WorkflowCanvasUpdateProbe.containerProjection = nil }
        let host = NSHostingView(rootView: HStack { ForEach(nodes) { node in WorkflowAssetContainerView(controller: c, node: node).frame(width: 140) } })
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close() }
        func settle() async throws { for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) } }
        try await settle(); #expect(calls.count == 8)
        calls.removeAll(); seconds = 0
        for i in 0..<3 { c.moveNode(id: nodes[0].id, x: Double(i * 10 + 100), y: 200); try await settle() }
        print("NQ container layout: 8 cards / 3 commits / projections=\(calls.values.reduce(0,+)) / CPU-path-seconds=\(seconds)")
        #expect(calls.isEmpty, "Layout must not rebuild all container content")
        #expect(await f.engine.submissions == 0)
        try await f.close()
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
        #expect(throws: WorkflowIssue.self) { try WorkflowContainerPresentation.submissionSnapshot(displayed: displayed, fresh: snapshot(run)) }
        run = fresh.runs[0]; run.planCheckpoint!.records[1].step.inputs["input"] = .data(.text("changed"))
        #expect(throws: WorkflowIssue.self) { try WorkflowContainerPresentation.submissionSnapshot(displayed: displayed, fresh: snapshot(run)) }
        let source = WorkflowLibrarySource.runtime(try .init(call: .init(address: records[1].address, stepID: records[1].id), port: "input", value: .data(.text("frozen")), itemID: "value", input: true))
        var own = fresh.runs[0]; own.id = UUID()
        let ownSnapshot = WorkflowContainerSnapshot(projectID: project, instanceID: instance, scope: .init(runID: own.id, path: [.node(a.id)]), stage: nil, runs: [own])
        #expect(ContainerProjectionIdentity.dependencies(snapshot: ownSnapshot, sources: [source], runs: [own, run]).map(\.id) == [own.id, run.id])
        #expect(throws: WorkflowIssue.self) { try WorkflowAssetContainer.sourceValues([source], runs: [own, run]) }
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


extension WorkflowWorkspacePresentationTests {
    @Test func collectionRuleTagDraftKeepsPendingInputAndOnlyCreatesOnEnabledSave() async throws {
        let f = try await RenderingWorkspaceFixture.make(), c = f.controller
        c.addBlankGraph(); c.addNode(operationID: WorkflowAssetContainer.previewID)
        let node = try #require(c.graph?.nodes.last), target = try #require(c.canvasInsertionTarget())
        let library = try SharedLibraryStore(fileURL: f.root.appendingPathComponent("tags.json"))
        let draft = WorkflowCollectionRuleDraft(controller: c, node: node, target: target, tagStore: library)
        draft.enabled = true; draft.tagName = "unfinished"
        #expect(draft.dirty)
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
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
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
        #expect(draft.dirty && !draft.applied && draft.newTagNames == ["retained"])
        let store = try SharedLibraryStore()
        let stale = WorkflowCollectionRuleDraft(controller: c, node: node, target: target, tagStore: store)
        stale.enabled = true; stale.tagIDs = [UUID()]
        await #expect(throws: WorkflowIssue.self) { try await stale.save() }
        #expect(stale.failure?.code == "container.issue.tagChanged" && !stale.applied)
        try await f.close()
    }
}

extension WorkflowWorkspacePresentationTests {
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
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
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
        await #expect(throws: WorkflowIssue.self) { try await draft.save() }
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
