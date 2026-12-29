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

    @Test func explicitTargetSurvivesInspectionButInvalidatesDeletionAndGraphChanges() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("workspace-target-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Test.dproject"), name: "Test")
        let runtime = WorkbenchSession(engine: WorkspaceNoInference(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No model") }, resolveImage: { throw DIssue("No model") })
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
            resolveText: { throw DIssue("No model") }, resolveImage: { throw DIssue("No model") }))
        await controller.load(); controller.addExample("text")
        let original = try #require(controller.graph)
        let a = try #require(original.nodes.first { $0.operationID == "d.text.input" })
        let b = try #require(original.nodes.first { $0.operationID == "d.text.rewrite" })
        let top = try #require(original.nodes.last)
        try #require(top.operationID == "d.text.confirm")
        let wire = try #require(original.connections.first { $0.sourceNode == a.id && $0.targetNode == b.id })
        for wire in original.connections { controller.disconnect(wire.id) }
        controller.moveNodes([.init(nodeID: a.id, x: 600, y: 450)], target: try #require(controller.canvasInsertionTarget()))
        controller.moveNodes([.init(nodeID: b.id, x: 900, y: 450)], target: try #require(controller.canvasInsertionTarget()))
        let uncoveredPosition = CGPoint(x: 650, y: 690)
        controller.moveNodes([.init(nodeID: top.id, x: uncoveredPosition.x, y: uncoveredPosition.y)], target: try #require(controller.canvasInsertionTarget()))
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
        try await host.waitForTestLayout { window.isKeyWindow }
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
            try await host.waitForTestLayout()
        }
        // Overlay the measured output with the front card's title, a draggable part of the plate.
        let output = try port(a.id, false, wire.sourcePort)
        let plate = try coverPlate()
        try #require(plate.scale == 1)
        let start = center(output)
        try #require(windowHit(start) === output)
        let titlePoint = plate.convert(CGPoint(x: plate.bounds.midX,
            y: WorkbenchDesign.Space.block + WorkflowNodePortLayout.titleHeight / 2), to: nil)
        controller.moveNodes([.init(nodeID: top.id, x: uncoveredPosition.x + start.x - titlePoint.x,
            y: uncoveredPosition.y - (start.y - titlePoint.y))], target: try #require(controller.canvasInsertionTarget()))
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
        controller.moveNodes([.init(nodeID: top.id, x: uncoveredPosition.x, y: uncoveredPosition.y)], target: try #require(controller.canvasInsertionTarget()))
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
        try await host.waitForTestLayout { controller.graph?.nodes.contains { $0.id == top.id } == false }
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

    @Test func actualWorkspaceIntentChangeInvalidatesPlanWhileInspectingDoesNot() async throws {
        let f=try await RenderingWorkspaceFixture.make(),c=f.controller;c.addExample("template")
        let graph=try #require(c.graph),a=graph.nodes[2].id,b=graph.nodes[3].id
        var controls:WorkflowCanvasUpdateProbe.Workspace?
        WorkflowCanvasUpdateProbe.workspace={controls=$0}
        defer { WorkflowCanvasUpdateProbe.workspace=nil }
        let host=NSHostingView(rootView:WorkflowCanvasView(controller:c,onTextModel:{},onImageModel:{},onImport:{_ in},onDestination:{},onPublishText:{},onReturnText:{_ in}));host.frame=CGRect(x:0,y:0,width:1200,height:800)
        func settle() async throws { try await host.waitForTestLayout() }
        try await settle();try #require(controls).open(a,0);try await settle()
        #expect(controls?.draftTarget == a)
        c.selectedNodeID=b;try await settle();#expect(controls?.draftTarget == a)
        try #require(controls).target(b);try await settle();#expect(controls?.draftTarget == nil)
        try #require(controls).open(a,0);try await settle();try #require(controls).range(1);try await settle()
        #expect(controls?.draftTarget == nil && c.graph == graph && c.runs.isEmpty)
        host.removeFromSuperview();try await f.close()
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
        _ = await f.owner.requestClose()
        #expect(!context.isCurrent(in: c))
        #expect(throws: SharedLibraryError.staleAnnotation) { try value.saveAnnotation(in: c, library: library, expected: annotation, value: .init(name: "late")) }
        try await f.close()
    }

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
        func settle() async throws { try await host.waitForTestLayout() }
        try await settle(); #expect(calls.count == 8)
        calls.removeAll(); seconds = 0
        for i in 0..<3 { c.moveNodes([.init(nodeID: nodes[0].id, x: Double(i * 10 + 100), y: 200)], target: try #require(c.canvasInsertionTarget())); try await settle() }
        print("NQ container layout: 8 cards / 3 commits / projections=\(calls.values.reduce(0,+)) / CPU-path-seconds=\(seconds)")
        #expect(calls.isEmpty, "Layout must not rebuild all container content")
        #expect(await f.engine.submissions == 0)
        try await f.close()
    }
}
