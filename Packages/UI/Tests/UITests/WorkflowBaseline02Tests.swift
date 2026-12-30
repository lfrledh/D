import DTestSupport
import AppKit
import DInference
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

actor Baseline02NoInferenceEngine: InferenceEngine {
    private(set) var calls = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        calls += 1
        throw DIssue("Hosting scroll must not execute inference")
    }
}

@Suite(.serialized) @MainActor
struct WorkflowBaseline02Tests {
    private let modelDefinition = WorkflowOperationDefinition(
        id: "d.test.model", title: "模型操作", detail: "", inputs: [], outputs: [], modelKind: .text
    )

    @Test func variantNamesKeepDistinctSuffixes() {
        #expect(ModelNodeUILocalization.remainder("Stable Audio 3 · Small Music", below: "Stable Audio 3 · Small Music").isEmpty)
        #expect(ModelNodeUILocalization.remainder("LTX 2.3 dev · 8-bit / Gemma", below: "LTX 2.3 dev") == "8-bit / Gemma")
        #expect(ModelNodeUILocalization.remainder("A2 · 4-bit", below: "A") == "A2 · 4-bit")
    }

    @Test func exactModelNamesKeepSeparateNodeInstancesAndAnnotations() {
        let choices = [WorkflowModelChoice(id: "text:A", kind: .text, displayName: "模型 A")]
        let first = WorkflowNode(operationID: modelDefinition.id, title: "写一首诗",
            parameters: ["modelID": .text("text:A")])
        let second = WorkflowNode(operationID: modelDefinition.id, title: "摘要",
            parameters: ["modelID": .text("text:A")])
        let a = WorkflowNodeIdentity.resolve(node: first, definition: modelDefinition,
            modelChoices: choices, assets: [], tools: [], language: nil)
        let b = WorkflowNodeIdentity.resolve(node: second, definition: modelDefinition,
            modelChoices: choices, assets: [], tools: [], language: nil)
        #expect(first.id != second.id)
        #expect(a.title == "写一首诗" && b.title == "摘要")
        #expect(a.annotation == nil && b.annotation == nil)
        #expect(a.detail == "模型操作 · 模型 A" && b.detail == a.detail)
        #expect(first.parameters["modelID"]?.string == "text:A" && second.parameters["modelID"]?.string == "text:A")
    }

    @Test func unboundAndUnknownModelsRemainExplicit() {
        let unbound = WorkflowNode(operationID: modelDefinition.id, title: "注释",
            parameters: ["modelID": .text("")])
        let unknown = WorkflowNode(operationID: modelDefinition.id, title: "注释",
            parameters: ["modelID": .text("text:exact-unavailable")])
        let empty = WorkflowNodeIdentity.resolve(node: unbound, definition: modelDefinition,
            modelChoices: [], assets: [], tools: [], language: nil)
        let missing = WorkflowNodeIdentity.resolve(node: unknown, definition: modelDefinition,
            modelChoices: [], assets: [], tools: [], language: nil)
        #expect(empty.title == "注释" && empty.detail == "模型操作 · 选择模型")
        #expect(missing.title == "注释")
        #expect(missing.detail == "模型操作 · 未识别的模型")
        #expect(unknown.parameters["modelID"]?.string == "text:exact-unavailable")
    }

    @Test func toolNameRequiresExactVersionAndDigest() throws {
        let tool = WorkflowToolDefinition(name: "固定工具", graph: WorkflowGraph())
        let reference = WorkflowToolReference(id: tool.id, version: tool.version,
            digest: try WorkflowPlanCompiler.digest(tool))
        var node = WorkflowNode(operationID: "d.control.invoke", title: "任务注释")
        node.control = .invoke(reference)
        let exact = WorkflowNodeIdentity.resolve(node: node, definition: nil,
            modelChoices: [], assets: [], tools: [tool], language: nil)
        #expect(exact.title == "任务注释" && exact.detail?.contains("固定工具") == true)
        node.control = .invoke(.init(id: tool.id, version: tool.version, digest: "changed"))
        let changed = WorkflowNodeIdentity.resolve(node: node, definition: nil,
            modelChoices: [], assets: [], tools: [tool], language: nil)
        #expect(changed.title == "任务注释" && changed.detail?.contains("未识别的工具") == true)
    }

    @Test func switchingBackWithoutPanningPersistsActiveGraphEvenAfterLateScroll() throws {
        let suite = "D.CanvasSwitch.Test." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let project = UUID(), instance = UUID()
        func context() -> WorkflowCanvasViewContext {
            .init(projectID: project, rootGraphID: UUID(), bodyPath: [], instanceID: instance)
        }
        let first = context(), second = context(), stale = context()
        let saved = WorkflowCanvasViewMemory(zoom: 1.5, rawVisibleCenter: .init(x: 15, y: 94), selectedNodeID: UUID())
        let fresh = WorkflowCanvasViewMemory(zoom: 1, rawVisibleCenter: .zero, selectedNodeID: nil)
        let store = WorkflowCanvasViewStateStore(settings: settings)
        store.activate(first, initial: saved)
        store.activate(second, initial: fresh)
        #expect(store.lastContext(projectID: project, instanceID: instance) == second)
        store.activate(first, initial: fresh)
        store.save(fresh, for: stale, makeCurrent: false)
        store.flush()
        let reopened = WorkflowCanvasViewStateStore(settings: settings)
        #expect(reopened.lastContext(projectID: project, instanceID: instance) == first)
        #expect(reopened.state(for: first) == saved)
        #expect(reopened.state(for: stale) == fresh)
        #expect(reopened.lastContext(projectID: project, instanceID: UUID()) == nil)
    }

    @Test func canvasViewsPersistBoundedExactInstancesWithoutPerEventWrites() throws {
        let suite = "D.CanvasViews.Test." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let project = UUID(), instance = UUID(), graph = UUID(), node = UUID()
        let outer = WorkflowCanvasViewContext(projectID: project, rootGraphID: graph, bodyPath: [], instanceID: instance)
        let inner = WorkflowCanvasViewContext(projectID: project, rootGraphID: graph,
            bodyPath: [.init(nodeID: node, slot: "true")], instanceID: instance)
        let other = WorkflowCanvasViewContext(projectID: project, rootGraphID: graph, bodyPath: [], instanceID: UUID())
        let memory = WorkflowCanvasViewStateStore(settings: settings, capacity: 2)
        for x in 0..<120 {
            memory.capture(zoom: 1.5, rawVisibleCenter: CGPoint(x: x, y: -42), selectedNodeID: node, for: outer)
        }
        #expect(memory.writeCount == 0 && settings.data(forKey: WorkflowCanvasViewStateStore.storageKey) == nil)
        memory.capture(zoom: 0.75, rawVisibleCenter: .init(x: -100, y: 400), selectedNodeID: nil, for: inner)
        memory.capture(zoom: 1.5, rawVisibleCenter: .init(x: 120, y: -42), selectedNodeID: node, for: outer, makeCurrent: false)
        #expect(memory.lastContext(projectID: project, instanceID: instance) == inner)
        memory.flush(); #expect(memory.writeCount == 1)
        let cold = WorkflowCanvasViewStateStore(settings: settings, capacity: 2)
        #expect(cold.state(for: outer) == memory.state(for: outer))
        #expect(cold.state(for: inner) == memory.state(for: inner))
        #expect(cold.state(for: other) == nil)
        #expect(cold.lastContext(projectID: project, instanceID: instance) == inner)
        cold.capture(zoom: 2, rawVisibleCenter: .zero, selectedNodeID: nil, for: other); cold.flush()
        let bounded = WorkflowCanvasViewStateStore(settings: settings, capacity: 2)
        #expect(bounded.state(for: outer) == nil && bounded.state(for: inner) != nil && bounded.state(for: other) != nil)
        let bytes = settings.data(forKey: WorkflowCanvasViewStateStore.storageKey)
        bounded.capture(zoom: .nan, rawVisibleCenter: .zero, selectedNodeID: nil, for: other)
        bounded.capture(zoom: 1, rawVisibleCenter: .init(x: CGFloat.infinity, y: 0), selectedNodeID: nil, for: other)
        bounded.flush(); #expect(settings.data(forKey: WorkflowCanvasViewStateStore.storageKey) == bytes)
        let deep = WorkflowCanvasViewContext(projectID: project, rootGraphID: graph,
            bodyPath: (0..<16).map { _ in .init(nodeID: UUID(), slot: "body") }, instanceID: instance)
        bounded.capture(zoom: 1.25, rawVisibleCenter: .init(x: 3, y: 4), selectedNodeID: nil, for: deep)
        bounded.flush()
        #expect(WorkflowCanvasViewStateStore(settings: settings).state(for: deep) == bounded.state(for: deep))
        let damaged = Data("invalid record".utf8); settings.set(damaged, forKey: WorkflowCanvasViewStateStore.storageKey)
        let protected = WorkflowCanvasViewStateStore(settings: settings)
        #expect(protected.invalidStoredRecord)
        protected.capture(zoom: 1, rawVisibleCenter: .zero, selectedNodeID: nil, for: outer); protected.flush()
        #expect(settings.data(forKey: WorkflowCanvasViewStateStore.storageKey) == damaged)
    }

    @Test(arguments: [false, true], [0, 1, 2, 3]) func coldCanvasHostRestoresZoomAndLogicalCenterWithoutEditingGraph(outsideExtent: Bool, mountCase: Int) async throws {
        let loadAfterMount = mountCase == 1 || mountCase == 3
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("canvas-cold-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "D.CanvasCold.Test." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Cold.dproject"), name: "Cold")
        let engine = Baseline02NoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No inference") }, resolveImage: { throw DIssue("No inference") })
        let original = WorkflowController(services: services); await original.load()
        original.addBlankGraph()
        if mountCase == 2 { original.addLanguageExample(.data) } else { original.addExample("text") }
        await original.save()
        let graph = try #require(original.graph)
        if mountCase == 2 {
            let branch = try #require(graph.nodes.first { $0.operationID == "d.control.branch" })
            original.openBody(nodeID: branch.id, slot: "then")
        }
        let displayGraph = try #require(original.graph), bodyPath = original.bodyPath
        if mountCase == 2 { #expect(!bodyPath.isEmpty) }
        let context = WorkflowCanvasViewContext(projectID: original.projectID, rootGraphID: graph.id,
            bodyPath: bodyPath.map(WorkflowCanvasBodyLocation.init), instanceID: original.projectInstanceID)
        let target = outsideExtent ? CGPoint(x: -100_000, y: -100_000) : CGPoint(x: 520, y: 280)
        let saved = WorkflowCanvasViewMemory(zoom: mountCase == 3 ? 1 : 1.5, rawVisibleCenter: target, selectedNodeID: displayGraph.nodes.last?.id)
        let before = WorkflowCanvasViewStateStore(settings: settings); before.save(saved, for: context); before.flush()
        let controller = WorkflowController(services: services)
        if !loadAfterMount { await controller.load() }
        #expect(controller.graph?.id != graph.id) // Unloaded or archive-first graph, never the saved last view.
        let graphs = original.graphs, runs = original.runs
        if mountCase == 2 {
            controller.selectedGraphID = graph.id
            for location in bodyPath { controller.openBody(nodeID: location.nodeID, slot: location.slot) }
        }
        let memory = WorkflowCanvasViewStateStore(settings: settings)
        var observed: WorkflowCanvasScrollObservation?
        var observedRoot: UUID?
        let view = WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .rememberingCanvas(in: memory).observingScroll { context, observation in
                observedRoot = context.rootGraphID
                observed = observation
            }
        let host = NSHostingView(rootView: RetainedContentHost(content: view, visible: mountCase != 3, identifier: "cold-retained-canvas", inheritsWindowSafeArea: mountCase != 3)
            .ignoresSafeArea(.container, edges: mountCase == 3 ? .top : []))
        host.frame = .init(x: 0, y: 0, width: 1080, height: 612)
        let window = NSWindow(contentRect: host.frame, styleMask: mountCase == 3 ? [.titled, .fullSizeContentView] : [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        if mountCase == 3 { window.orderFront(nil) }
        if loadAfterMount {
            try await host.waitForTestLayout()
            #expect(controller.projectID == nil)
            await controller.load()
        }
        if mountCase == 3 {
            try await host.waitForTestLayout()
            host.rootView = RetainedContentHost(content: view, visible: true, identifier: "cold-retained-canvas", inheritsWindowSafeArea: false)
                .ignoresSafeArea(.container, edges: .top)
        }
        func firstProbe(_ view: NSView) -> WorkflowCanvasViewportInput.ProbeView? {
            if let probe = view as? WorkflowCanvasViewportInput.ProbeView { return probe }
            return view.subviews.lazy.compactMap(firstProbe).first
        }
        // Opening a project shows its last graph or body with every node fitted
        // (D-UI-START-02 2.10), whichever graph the project loads first.
        for _ in 0..<80 {
            if mountCase != 3 { host.layoutSubtreeIfNeeded() }
            if controller.graph?.id == displayGraph.id, let observed, observed.zoom <= 1,
               abs(observed.zoom - saved.zoom) > 0.001 || mountCase == 3,
               firstProbe(host)?.navigationID == nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let opened = try #require(observed)
        #expect(controller.rootGraph?.id == graph.id && controller.bodyPath == bodyPath)
        #expect(opened.zoom > 0 && opened.zoom <= 1 && !opened.hasReachedRestoredCenter(target))
        #expect(memory.state(for: context)?.zoom == opened.zoom)
        let openedClip = try #require(firstProbe(host)?.enclosingScrollView).contentView
        let openedLayout = try #require(firstProbe(host)?.wheelLayout(openedClip.bounds.size))
        for node in displayGraph.nodes {
            let raw = WorkflowGraphGeometry(graph: displayGraph, tools: controller.tools, registry: controller.registry).rawPosition(node.id)
            let origin = openedLayout.rawPoint(screenPoint: .zero, offset: openedClip.bounds.origin)
            let end = openedLayout.rawPoint(screenPoint: CGPoint(x: openedClip.bounds.width, y: openedClip.bounds.height), offset: openedClip.bounds.origin)
            #expect(raw.x > origin.x && raw.x < end.x && raw.y > origin.y && raw.y < end.y, "Every node is in view on first display")
        }
        // Coming back to a graph within the same session restores its saved view.
        let elsewhere = try #require(controller.graphs.first { $0.id != graph.id })
        controller.selectedGraphID = elsewhere.id
        try await waitForTestState(.seconds(2), poll: .milliseconds(15)) {
            if mountCase != 3 { host.layoutSubtreeIfNeeded() }
            return observedRoot == elsewhere.id
        }
        memory.save(saved, for: context, makeCurrent: false)
        controller.selectedGraphID = graph.id
        for location in bodyPath { controller.openBody(nodeID: location.nodeID, slot: location.slot) }
        for _ in 0..<80 {
            if mountCase != 3 { host.layoutSubtreeIfNeeded() }
            if observedRoot == graph.id, let observed, abs(observed.zoom - saved.zoom) < 0.001,
               observed.hasReachedRestoredCenter(target) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(observedRoot == graph.id)
        let actual = try #require(observed)
        #expect(controller.rootGraph?.id == graph.id && controller.graph?.id == displayGraph.id)
        #expect(controller.bodyPath == bodyPath && controller.errorMessage == nil)
        #expect(abs(actual.zoom - saved.zoom) < 0.001)
        #expect(actual.hasReachedRestoredCenter(target))
        #expect(controller.graphs == graphs && controller.runs == runs && !controller.canUndo)
        #expect(await engine.calls == 0)
        #expect(memory.state(for: context)?.rawVisibleCenter == actual.visibleRawCenter)
        // Check the first cold presentation before resize can repair native geometry.
        let initialProbe = try #require(firstProbe(host))
        let initialScroll = try #require(initialProbe.enclosingScrollView)
        let initialLayout = try #require(initialProbe.wheelLayout(initialScroll.contentView.bounds.size))
        let initialDocument = try #require(initialScroll.documentView)
        #expect(abs(initialDocument.frame.width - initialLayout.contentSize.width) < 1)
        #expect(abs(initialDocument.frame.height - initialLayout.contentSize.height) < 1)
        #expect(initialProbe.navigationID == nil)
        if !outsideExtent {
            // Resize the owner. Resizing just its content view gets undone when
            // mount case 3 reattaches the host, invalidating the canvas AX tree.
            window.setContentSize(NSSize(width: 1240, height: 760))
            try await host.waitForTestLayout()
            #expect(abs(try #require(observed).visibleRawCenter.x - 520) < 1)
            #expect(abs(try #require(observed).visibleRawCenter.y - 280) < 1)
        }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        let scroll = try #require(probe.enclosingScrollView)
        let nativeGeometry = WorkflowGraphGeometry(graph: try #require(controller.graph), tools: controller.tools, registry: controller.registry)
        let nativeLayout = WorkflowCanvasViewportGeometry(graphSize: nativeGeometry.size,
            viewportSize: scroll.contentView.bounds.size, zoom: saved.zoom, translation: nativeGeometry.translation)
        var wanted = scroll.contentView.bounds
        wanted.origin = nativeLayout.centeredOffset(on: target)
        let reachable = scroll.contentView.constrainBoundsRect(wanted).origin
        #expect(abs(scroll.contentView.bounds.minX - reachable.x) < 1)
        #expect(abs(scroll.contentView.bounds.minY - reachable.y) < 1)
        // Cold restoration was verified above, before showing or resizing an offscreen fixture.
        // Exercise the same user gesture after every mount variant, on this window's live canvas.
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(previousPolicy) }
        HostingControlClick.presentKeyWindow(window)
        try #require(window.isKeyWindow && window.isVisible && probe.window === window)
        if mountCase == 3 {
            // The hidden test window may have been ordered in before this host
            // became the active application. Keep a published control intact.
            // If missing, let AppKit publish the detached state before remounting
            // this same host. Never substitute a different canvas or a direct action.
            if !HostingControlClick.contains("workflow-canvas-hand", in: host) {
                let placeholder = NSView(frame: host.frame)
                window.contentView = placeholder
                try await placeholder.waitForTestLayout { host.window == nil && probe.window == nil }
                window.contentView = host
            }
            try await host.waitForTestLayout {
                probe.window === window && HostingControlClick.contains("workflow-canvas-hand", in: host)
            }
            try #require(probe.window === window)
            #expect(host.bounds.size == (outsideExtent ? NSSize(width: 1080, height: 612) : NSSize(width: 1240, height: 760)))
        }
        let hand = try #require(HostingControlClick.control("workflow-canvas-hand", in: host))
        if hand.selected != true {
            try #require(HostingControlClick.send(to: hand, in: host))
        }
        try await waitForTestState(.milliseconds(600), poll: .milliseconds(15)) { probe.tool == .hand && !probe.isHiddenOrHasHiddenAncestor && probe.navigationID == nil }
        try #require(probe.tool == .hand && !probe.isHiddenOrHasHiddenAncestor && probe.navigationID == nil)
        let clip = scroll.contentView
        let bounds = clip.bounds
        let layout = try #require(probe.wheelLayout(bounds.size))
        let presentationRoot = host.superview ?? host
        let points = [0.5, 0.25, 0.75].flatMap { x in
            [0.5, 0.25, 0.75].map { y in CGPoint(x: bounds.width * x, y: bounds.height * y) }
        }
        let blank = try #require(points.first { p in
            guard probe.pointerTarget(p, bounds.origin, bounds.size) == .blank else { return false }
            let loc = CGPoint(x: bounds.minX + p.x, y: clip.isFlipped ? bounds.minY + p.y : bounds.maxY - p.y)
            let w = clip.convert(loc, to: nil)
            guard let hit = presentationRoot.hitTest(presentationRoot.superview?.convert(w, from: nil) ?? w) else { return false }
            return hit === scroll || hit.isDescendant(of: scroll)
        }, "No unobscured blank point on the fixture canvas")
        let loc = CGPoint(x: bounds.minX + blank.x, y: clip.isFlipped ? bounds.minY + blank.y : bounds.maxY - blank.y)
        let from = clip.convert(loc, to: nil)
        let proposals = [bounds.offsetBy(dx: 80, dy: 50), bounds.offsetBy(dx: -80, dy: -50)]
        let destination = try #require(proposals.map { clip.constrainBoundsRect($0).origin }.first {
            hypot($0.x - bounds.minX, $0.y - bounds.minY) >= 10
        }, "The native clip must have room for the test gesture")
        let to = CGPoint(x: from.x - (destination.x - bounds.minX), y: from.y + (destination.y - bounds.minY))
        try #require(HostingControlClick.send(from: from, to: to, in: window), "The owner window must receive down/drag/up")
        let expected = layout.visibleRawCenter(offset: destination)
        for _ in 0..<40 {
            if let current = memory.state(for: context)?.rawVisibleCenter,
               hypot(current.x - expected.x, current.y - expected.y) < 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        // Keep the existing post-gesture settling interval; a later layout must not reset the camera.
        try await host.waitForTestLayout()
        let changed = try #require(memory.state(for: context))
        #expect(abs(clip.bounds.minX - destination.x) < 1 && abs(clip.bounds.minY - destination.y) < 1)
        #expect(hypot(changed.rawVisibleCenter.x - expected.x, changed.rawVisibleCenter.y - expected.y) < 1)
        #expect(changed.rawVisibleCenter != actual.visibleRawCenter)
        #expect(controller.graphs == graphs && controller.runs == runs && !controller.canUndo)
        memory.flush()
        #expect(WorkflowCanvasViewStateStore(settings: settings).state(for: context) == changed)
    }

    @Test func viewMemorySeparatesNestedBodiesAndRestoresSelection() {
        let project = UUID(), root = UUID(), node = UUID()
        let outer = WorkflowCanvasViewContext(projectID: project, rootGraphID: root, bodyPath: [])
        let inner = WorkflowCanvasViewContext(projectID: project, rootGraphID: root,
            bodyPath: [.init(nodeID: node, slot: "body")])
        var memory = WorkflowCanvasViewStateStore()
        let outerState = WorkflowCanvasViewMemory(zoom: 1.8,
            rawVisibleCenter: CGPoint(x: 440, y: 210), selectedNodeID: node)
        let innerState = WorkflowCanvasViewMemory(zoom: 0.5,
            rawVisibleCenter: CGPoint(x: 20, y: 90), selectedNodeID: nil)
        memory.save(outerState, for: outer)
        memory.save(innerState, for: inner)
        #expect(memory.state(for: outer) == outerState)
        #expect(memory.state(for: inner) == innerState)
        #expect(memory.state(for: .init(projectID: UUID(), rootGraphID: root, bodyPath: [])) == nil)
    }

    @Test func capturedLogicalCenterSurvivesPaddingAndZoomChanges() {
        let context = WorkflowCanvasViewContext(projectID: UUID(), rootGraphID: UUID(), bodyPath: [])
        var memory = WorkflowCanvasViewStateStore()
        let geometry = WorkflowCanvasViewportGeometry(graphSize: CGSize(width: 1400, height: 900),
            viewportSize: CGSize(width: 500, height: 400), zoom: 1.8,
            translation: CGSize(width: 150, height: 24))
        let manuallyObserved = geometry.visibleRawCenter(offset: CGPoint(x: 737, y: 519))
        memory.capture(zoom: 1.8, rawVisibleCenter: manuallyObserved,
            selectedNodeID: UUID(), for: context)
        #expect(memory.state(for: context)?.rawVisibleCenter == manuallyObserved)
    }

    @Test func nodeDragHostingMeasuresPresentationWork() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("node-drag-perf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Scroll.dproject"), name: "Scroll")
        let engine = Baseline02NoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No model in scroll test") },
            resolveImage: { throw DIssue("No model in scroll test") })
        let controller = WorkflowController(services: services)
        await controller.load()
        controller.addExample("text")
        let originalGraph = try #require(controller.graph)
        var portCenters: [WorkflowPortIdentity: CGPoint] = [:]
        let view = WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .observingPortCenters { portCenters = $0 }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 860, height: 580)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func graphScrollView() -> NSScrollView? {
            descendants(host).compactMap { $0 as? NSScrollView }.first {
                ($0.documentView?.frame.width ?? 0) >= 1_400 && ($0.documentView?.frame.height ?? 0) >= 900
            }
        }
        var scroll: NSScrollView?
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            scroll = graphScrollView()
            if scroll != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let canvas = try #require(scroll)
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        try await host.waitForTestLayout {
            probe.wheelLayout(canvas.contentView.bounds.size) != nil &&
            portCenters.keys.contains { $0.nodeID == originalGraph.nodes.first?.id }
        }
        let dragZoom = try #require(probe.wheelLayout(canvas.contentView.bounds.size)).zoom
        let node = try #require(originalGraph.nodes.first)
        let port = try #require(portCenters.keys.first { $0.nodeID == node.id })
        let originalPort = try #require(portCenters[port])
        let nativePort = try #require(descendants(host).compactMap { $0 as? WorkflowPortDragView }.first { $0.port == port })
        let nativeStart = nativePort.convert(CGPoint(x: nativePort.bounds.midX, y: nativePort.bounds.midY), to: host)
        let originalPosition = WorkflowGraphGeometry(graph: originalGraph).rawPosition(node.id)
        let pointer = probe.onPointer
        let sessionID = UUID()
        func update(_ phase: WorkflowCanvasPointerUpdate.Phase, _ delta: CGSize) {
            pointer(.init(phase: phase, sessionID: sessionID, target: .node(node.id),
                startPoint: .zero, startOffset: canvas.contentView.bounds.origin,
                viewport: canvas.contentView.bounds.size, translation: delta, extendingSelection: false))
        }
        update(.began, CGSize(width: 6, height: 0))
        try await host.waitForTestLayout {
            nativePort.window === window && portCenters[port] != nil
        }
        var surfaceUpdates = 0, nodeUpdates: [UUID: Int] = [:], wireBuilds = 0, hitSeconds = 0.0
        WorkflowCanvasUpdateProbe.surfaceBody = { surfaceUpdates += 1 }
        WorkflowCanvasUpdateProbe.nodeBody = { nodeUpdates[$0, default: 0] += 1 }
        WorkflowCanvasUpdateProbe.wireHitBuild = { wireBuilds += 1; hitSeconds += $0 }
        defer {
            WorkflowCanvasUpdateProbe.surfaceBody = nil
            WorkflowCanvasUpdateProbe.nodeBody = nil
            WorkflowCanvasUpdateProbe.wireHitBuild = nil
        }
        var positions: [CGPoint] = []
        var nativePositions: [CGPoint] = []
        for frame in 1...36 {
            update(.changed, CGSize(width: frame * 4, height: frame * 2))
            try await Task.sleep(for: .milliseconds(16))
            host.layoutSubtreeIfNeeded()
            positions.append(try #require(portCenters[port]))
            nativePositions.append(nativePort.convert(CGPoint(x: nativePort.bounds.midX, y: nativePort.bounds.midY), to: host))
        }
        print("NODE_DRAG frames=36 surface=\(surfaceUpdates) cards=\(nodeUpdates.values.reduce(0,+)) stationaryCards=\(nodeUpdates.filter { $0.key != node.id }.values.reduce(0,+)) hitBuilds=\(wireBuilds) hitMs=\(hitSeconds * 1000) positions=\(Set(positions.map { Int($0.x) }).count)")
        #expect(surfaceUpdates == 0 && nodeUpdates.isEmpty && wireBuilds == 0)
        #expect(Set(nativePositions.map { Int($0.x) }).count >= 20)
        #expect(abs(nativePositions.last!.x - nativeStart.x - 144) < 1)
        #expect(descendants(host).contains { $0 === nativePort }, "Keep the native port identity")
        #expect(controller.graph == originalGraph, "Preview must not write the graph")
        #expect(Set(positions.map { Int($0.x) }).count >= 20, "Actual displayed port centers must move during the gesture")
        // Port centers and saved positions use graph units; the pointer moved screen points.
        #expect(abs((positions.last!.x - originalPort.x) * dragZoom - 144) < 1)
        update(.ended, CGSize(width: 144, height: 72))
        try await host.waitForTestLayout { controller.graph != originalGraph }
        let moved = try #require(controller.graph)
        let movedPosition = WorkflowGraphGeometry(graph: moved).rawPosition(node.id)
        #expect(abs(movedPosition.x - originalPosition.x - 144 / dragZoom) < 0.001 && abs(movedPosition.y - originalPosition.y - 72 / dragZoom) < 0.001)
        controller.undo()
        #expect(controller.graph == originalGraph, "One Undo must restore the graph")
        func relativeX() -> CGFloat {
            nativePort.convert(CGPoint(x: nativePort.bounds.midX, y: nativePort.bounds.midY), to: host).x
        }
        try await host.waitForTestLayout { abs(relativeX() - nativeStart.x) < 1 }
        // A cancelled preview may leave the saved graph bounds, but must restore
        // the real card/port and not create a layout edit.
        let cancelledPointer = probe.onPointer
        let cancelledID = UUID()
        func cancelUpdate(_ phase: WorkflowCanvasPointerUpdate.Phase, _ delta: CGSize) {
            cancelledPointer(.init(phase: phase, sessionID: cancelledID, target: .node(node.id),
                startPoint: .zero, startOffset: canvas.contentView.bounds.origin,
                viewport: canvas.contentView.bounds.size, translation: delta, extendingSelection: false))
        }
        let beforeCancel = nativePort.convert(CGPoint(x: nativePort.bounds.midX, y: nativePort.bounds.midY), to: host)
        cancelUpdate(.began, CGSize(width: 6, height: 0))
        cancelUpdate(.changed, CGSize(width: -800, height: -500))
        try await host.waitForTestLayout { abs(relativeX() - beforeCancel.x + 800) < 1 }
        let outside = nativePort.convert(CGPoint(x: nativePort.bounds.midX, y: nativePort.bounds.midY), to: host)
        #expect(abs(outside.x - beforeCancel.x + 800) < 1)
        #expect(controller.graph == originalGraph)
        cancelUpdate(.cancelled, CGSize(width: -800, height: -500))
        try await host.waitForTestLayout { abs(relativeX() - beforeCancel.x) < 1 }
        let restored = nativePort.convert(CGPoint(x: nativePort.bounds.midX, y: nativePort.bounds.midY), to: host)
        #expect(abs(restored.x - beforeCancel.x) < 1)
        #expect(controller.graph == originalGraph)
        let receivers = descendants(host).compactMap { $0 as? WorkflowConnectionHitView }
        nativePort.onChange(CGSize(width: 12, height: 10))
        try await host.waitForTestLayout { nativePort.window === window }
        surfaceUpdates = 0; nodeUpdates = [:]; wireBuilds = 0
        for tick in 1...36 {
            nativePort.onChange(CGSize(width: tick * 3, height: tick * 2))
            try await Task.sleep(for: .milliseconds(16)); host.layoutSubtreeIfNeeded()
        }
        print("R15_WIRE_PREVIEW ticks36 surface=\(surfaceUpdates) cards=\(nodeUpdates.values.reduce(0,+)) hitBuilds=\(wireBuilds)")
        #expect(surfaceUpdates == 0 && nodeUpdates.isEmpty && wireBuilds == 0)
        #expect(!receivers.isEmpty && receivers.allSatisfy { receiver in descendants(host).contains { $0 === receiver } })
        nativePort.onEnd(nil)
        try await host.waitForTestLayout { nativePort.window === window }
        #expect(controller.graph == originalGraph)
        #expect(await engine.calls == 0)
    }

    @Test func zoomDoesNotRebuildUnrelatedLibraryContent() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("canvas-zoom-boundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Zoom.dproject"), name: "Zoom")
        let engine = Baseline02NoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No model in zoom test") },
            resolveImage: { throw DIssue("No model in zoom test") })
        let controller = WorkflowController(services: services)
        await controller.load()
        controller.addExample("text")
        let graphBefore = try #require(controller.graph)
        let undoBefore = controller.canUndo
        var libraryBuilds = 0
        var insertionPoint: (() -> CGPoint?)?
        var libraryGraph: UUID?
        var observations: [WorkflowCanvasScrollObservation] = []
        var observedContexts: [WorkflowCanvasViewContext] = []
        func makeView(_ owner: WorkflowController) -> WorkflowCanvasView {
            WorkflowCanvasView(controller: owner, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in },
            libraryContent: { mode, point, _ in
                libraryBuilds += 1
                libraryGraph = owner.graph?.id
                if mode == .nodes { insertionPoint = point }
                return AnyView(Text(owner.graph?.name ?? "No graph"))
            }).observingScroll { context, observation in
                observedContexts.append(context); observations.append(observation)
            }
        }
        let host = NSHostingView(rootView: makeView(controller))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 720)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        try await host.waitForTestLayout {
            libraryBuilds > 0 && !observations.isEmpty && insertionPoint?() != nil
        }
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        let scroll = try #require(probe.enclosingScrollView)
        try #require(libraryBuilds > 0 && !observations.isEmpty)
        let firstZoom = try #require(observations.last).zoom
        let capturedInsertion = try #require(insertionPoint)
        let initialPoint = try #require(capturedInsertion())
        var canvasBuilds = 0
        WorkflowCanvasUpdateProbe.canvasBody = { canvasBuilds += 1 }
        defer { WorkflowCanvasUpdateProbe.canvasBody = nil }
        libraryBuilds = 0; observations.removeAll()
        // This exercises the production receiver and real layout in a hidden
        // host. It is an update-boundary counterexample, not desktop input/FPS.
        for step in 0..<16 {
            let clip = scroll.contentView
            probe.onWheel(step < 8 ? 5 : -5,
                CGPoint(x: clip.bounds.width * 0.4, y: clip.bounds.height * 0.4),
                clip.bounds.origin, clip.bounds.size)
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            let currentPoint = try #require(capturedInsertion())
            let observedCenter = try #require(observations.last).visibleRawCenter
            #expect(currentPoint == observedCenter)
        }
        try #require(observations.contains { abs($0.zoom - firstZoom) > 0.1 }, "Zoom must actually change")
        #expect(abs(try #require(observations.last).zoom - firstZoom) < 0.001)
        #expect(controller.graph == graphBefore && controller.canUndo == undoBefore)
        #expect(await engine.calls == 0)
        print("CANVAS_ZOOM_BOUNDARY steps=16 canvas=\(canvasBuilds) library=\(libraryBuilds) observations=\(observations.count) desktopFPS=NOT_MEASURED")
        #expect(canvasBuilds == 0 && libraryBuilds == 0)
        #expect(observations.contains { $0.visibleRawCenter != initialPoint })

        // A source change must still rebuild the library; an old callback must
        // not acquire the replacement graph's insertion point.
        controller.addBlankGraph()
        #expect(capturedInsertion() == nil)
        try await host.waitForTestLayout {
            libraryBuilds > 0 && libraryGraph == controller.graph?.id && insertionPoint?() != nil
        }
        #expect(libraryBuilds > 0 && libraryGraph == controller.graph?.id)
        let replacementInsertion = try #require(insertionPoint)
        let oldWheel = probe.onWheel
        let oldTakeover = probe.onNavigationTakeover
        let oldPan = probe.onPan
        #expect(replacementInsertion() != nil && capturedInsertion() == nil)

        // Even the same saved graph IDs in a replacement controller are a new
        // owner. The old getter must not follow the new controller's camera.
        await controller.save()
        try #require(controller.errorMessage == nil)
        let replacement = WorkflowController(services: services)
        await replacement.load()
        replacement.selectedGraphID = controller.selectedGraphID
        try #require(replacement.graph?.id == controller.graph?.id)
        let priorObservations = observations.count
        host.rootView = makeView(replacement)
        try await waitForTestState(.seconds(2)) {
            host.layoutSubtreeIfNeeded()
            return replacementInsertion() == nil && insertionPoint?() != nil
        }
        oldTakeover() // A late old host must not cancel the new owner's restoration.
        try await host.waitForTestLayout {
            replacementInsertion() == nil && insertionPoint?() != nil && observations.count > priorObservations
        }
        #expect(replacementInsertion() == nil)
        let currentInsertion = try #require(insertionPoint)
        #expect(currentInsertion() != nil)
        let replacementZoom = try #require(observations.last).zoom
        let replacementCenter = try #require(observations.last).visibleRawCenter
        let replacementGraphID = try #require(replacement.selectedGraphID)
        oldWheel(12, .init(x: 100, y: 100), scroll.contentView.bounds.origin, scroll.contentView.bounds.size)
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        #expect(try #require(observations.last).zoom == replacementZoom)
        // An old owner can finish after the new owner has moved to another
        // graph. It must not overwrite the replacement owner's saved camera.
        replacement.selectedGraphID = graphBefore.id
        try await host.waitForTestLayout { observedContexts.last?.rootGraphID == graphBefore.id }
        oldPan(false, .init(x: 123, y: 456), scroll.contentView.bounds.size)
        let observationsBeforeReturn = observations.count
        replacement.selectedGraphID = replacementGraphID
        try await host.waitForTestLayout {
            observations.count > observationsBeforeReturn && observedContexts.last?.rootGraphID == replacementGraphID
        }
        try #require(observations.count > observationsBeforeReturn)
        #expect(observedContexts.last?.rootGraphID == replacementGraphID)
        let restored = try #require(observations.last)
        #expect(abs(restored.zoom - replacementZoom) < 0.001)
        #expect(abs(restored.visibleRawCenter.x - replacementCenter.x) < 2)
        #expect(abs(restored.visibleRawCenter.y - replacementCenter.y) < 2)
        #expect(await engine.calls == 0)
    }

    @Test func manualHostingScrollRestoresActualOffsetAfterGraphSwitch() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("baseline02-scroll-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Scroll.dproject"), name: "Scroll")
        let engine = Baseline02NoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No model in scroll test") },
            resolveImage: { throw DIssue("No model in scroll test") })
        let controller = WorkflowController(services: services)
        await controller.load()
        controller.addExample("text")
        let originalGraph = try #require(controller.graph)
        let originalContext = WorkflowCanvasViewContext(projectID: controller.projectID,
            rootGraphID: originalGraph.id, bodyPath: [], instanceID: controller.projectInstanceID)
        var observations: [WorkflowCanvasViewContext: [CGPoint]] = [:]
        let view = WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .observingScroll { context, observation in
                observations[context, default: []].append(observation.contentOffset)
            }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 860, height: 580)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func graphScrollView() -> NSScrollView? {
            descendants(host).compactMap { $0 as? NSScrollView }.first {
                ($0.documentView?.frame.width ?? 0) >= 1_400 && ($0.documentView?.frame.height ?? 0) >= 900
            }
        }
        var scroll: NSScrollView?
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            scroll = graphScrollView()
            if scroll != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let canvas = try #require(scroll)
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        // Hosting measurement: production pan callback + actual native clip updates.
        // This does not simulate desktop mouse routing or measure desktop FPS.
        try await host.waitForTestLayout { observations[originalContext]?.isEmpty == false }
        probe.onPan(true, canvas.contentView.bounds.origin, canvas.contentView.bounds.size)
        try await host.waitForTestLayout { probe.enclosingScrollView === canvas }
        var canvasUpdates = 0, surfaceUpdates = 0, retainedUpdates = 0
        WorkflowCanvasUpdateProbe.canvasBody = { canvasUpdates += 1 }
        WorkflowCanvasUpdateProbe.surfaceBody = { surfaceUpdates += 1 }
        WorkbenchCategoryUpdateProbe.retainedUpdate = { retainedUpdates += 1 }
        defer {
            WorkflowCanvasUpdateProbe.canvasBody = nil
            WorkflowCanvasUpdateProbe.surfaceBody = nil
            WorkbenchCategoryUpdateProbe.retainedUpdate = nil
        }
        let observedBefore = observations[originalContext]?.count ?? 0
        var offsets: [CGPoint] = []
        let graphBefore = controller.graph
        for frame in 1...36 {
            canvas.contentView.scroll(to: CGPoint(x: 237 + frame * 3, y: 119 + frame * 2))
            canvas.reflectScrolledClipView(canvas.contentView)
            try await Task.sleep(for: .milliseconds(16))
            host.layoutSubtreeIfNeeded()
            offsets.append(canvas.contentView.bounds.origin)
        }
        #expect(Set(offsets.map { Int($0.x) }).count >= 20)
        #expect(canvasUpdates == 0 && retainedUpdates == 0)
        #expect((observations[originalContext]?.count ?? 0) == observedBefore)
        #expect(controller.graph == graphBefore)
        print("CANVAS_PAN frames=36 canvas=\(canvasUpdates) surface=\(surfaceUpdates) retained=\(retainedUpdates) offsets=\(Set(offsets.map { Int($0.x) }).count)")
        probe.onPan(false, canvas.contentView.bounds.origin, canvas.contentView.bounds.size)
        let actual = canvas.contentView.bounds.origin
        #expect(actual.x > 20 && actual.y > 20, "The source graph must be manually scrolled before restoration")
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if observations[originalContext]?.contains(where: {
                abs($0.x - actual.x) < 2 && abs($0.y - actual.y) < 2
            }) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(observations[originalContext]?.contains(where: {
            abs($0.x - actual.x) < 2 && abs($0.y - actual.y) < 2
        }) == true)
        controller.addBlankGraph()
        let blankGraph = try #require(controller.graph)
        #expect(blankGraph.id != originalGraph.id)
        let blankContext = WorkflowCanvasViewContext(projectID: controller.projectID,
            rootGraphID: blankGraph.id, bodyPath: [], instanceID: controller.projectInstanceID)
        var blankOffset = CGPoint(x: CGFloat.infinity, y: CGFloat.infinity)
        let blankGeometry = WorkflowGraphGeometry(graph: blankGraph, tools: controller.tools,
            registry: controller.registry)
        func expectedBlankOffset(_ scroll: NSScrollView) -> CGPoint {
            let layout = WorkflowCanvasViewportGeometry(graphSize: blankGeometry.size,
                viewportSize: scroll.contentView.bounds.size, zoom: 1,
                translation: blankGeometry.translation)
            return layout.centeredOffset(on: layout.centerRawPoint)
        }
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            let blankScroll = graphScrollView()
            blankOffset = blankScroll?.contentView.bounds.origin ?? blankOffset
            let expected = blankScroll.map(expectedBlankOffset) ?? .zero
            if observations[blankContext]?.contains(where: {
                abs($0.x - expected.x) < 2 && abs($0.y - expected.y) < 2
            }) == true && abs(blankOffset.x - expected.x) < 2 && abs(blankOffset.y - expected.y) < 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let blankScroll = try #require(graphScrollView())
        let expected = expectedBlankOffset(blankScroll)
        #expect(observations[blankContext]?.contains(where: {
            abs($0.x - expected.x) < 2 && abs($0.y - expected.y) < 2
        }) == true, "The blank graph must mount and report its reset offset before switching back")
        #expect(abs(blankOffset.x - expected.x) < 2 && abs(blankOffset.y - expected.y) < 2)
        let blankProbe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        blankProbe.onWheel(30, CGPoint(x: 100, y: 100), blankScroll.contentView.bounds.origin,
                           blankScroll.contentView.bounds.size)
        try await host.waitForTestLayout { graphScrollView() === blankScroll }
        controller.selectedGraphID = originalGraph.id
        var restored = CGPoint.zero
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            restored = graphScrollView()?.contentView.bounds.origin ?? .zero
            if abs(restored.x - actual.x) < 2 && abs(restored.y - actual.y) < 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abs(restored.x - actual.x) < 2 && abs(restored.y - actual.y) < 2)
        let resumedProbe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        let finishOldPan = resumedProbe.onPan
        let resumedScroll = try #require(graphScrollView())
        finishOldPan(true, resumedScroll.contentView.bounds.origin, resumedScroll.contentView.bounds.size)
        resumedScroll.contentView.scroll(to: CGPoint(x: actual.x + 71, y: actual.y + 43))
        resumedScroll.reflectScrolledClipView(resumedScroll.contentView)
        let interrupted = resumedScroll.contentView.bounds.origin
        let interruptedSize = resumedScroll.contentView.bounds.size
        try await host.waitForTestLayout { resumedScroll.contentView.bounds.origin == interrupted }
        controller.selectedGraphID = blankGraph.id
        try await host.waitForTestLayout {
            guard let active = graphScrollView() else { return false }
            let point = active.contentView.bounds.origin
            return controller.graph?.id == blankGraph.id && hypot(point.x - interrupted.x, point.y - interrupted.y) > 2
        }
        finishOldPan(false, interrupted, interruptedSize)
        controller.selectedGraphID = originalGraph.id
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            restored = graphScrollView()?.contentView.bounds.origin ?? .zero
            if abs(restored.x - interrupted.x) < 2 && abs(restored.y - interrupted.y) < 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abs(restored.x - interrupted.x) < 2 && abs(restored.y - interrupted.y) < 2,
                "Cancellation must save the old context at its captured zoom")
        let restoredGraph = try #require(controller.graph)
        let connection = try #require(restoredGraph.connections.first)
        let scope = WorkflowCanvasScope(rootGraphID: restoredGraph.id, rootRevision: restoredGraph.revision,
            graphID: restoredGraph.id, bodyPath: [], projectID: controller.projectID,
            instanceID: controller.projectInstanceID)
        #expect(WorkflowCanvasConnectionEditing.disconnect(connection, scope: scope, controller: controller))
        let once = controller.graph
        #expect(!WorkflowCanvasConnectionEditing.disconnect(connection, scope: scope, controller: controller))
        #expect(controller.graph == once)
        controller.undo()
        #expect(controller.graph?.connections == restoredGraph.connections)
        #expect(controller.graph?.layout == restoredGraph.layout)
        #expect(controller.runs.isEmpty)
        #expect(await engine.calls == 0)
        try await controller.close()
        try await store.close()
    }

    @Test func viewportMeasurementsDoNotRebuildUnrelatedWorkspaceContent() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("viewport-scope-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Viewport.dproject"), name: "Viewport")
        let engine = Baseline02NoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No inference") }, resolveImage: { throw DIssue("No inference") })
        let controller = WorkflowController(services: services); await controller.load(); controller.addExample("text")
        let graph = controller.graph, undo = controller.canUndo
        var fitStates: [Bool] = []
        WorkflowCanvasUpdateProbe.fitReady = { fitStates.append($0) }
        defer { WorkflowCanvasUpdateProbe.fitReady = nil }
        let host = NSHostingView(rootView: WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in }))
        host.frame = .init(x: 0, y: 0, width: 1080, height: 612)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close() }
        func descendants(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + descendants($0) } }
        try await host.waitForTestLayout()
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        let scroll = try #require(probe.enclosingScrollView)
        let measured = WorkflowCanvasViewportMeasurement(clip: scroll.contentView.bounds.size, surfaceWidth: scroll.frame.width)
        #expect(fitStates.last == true, "The first native measurement must enable Fit")
        fitStates.removeAll()
        var canvas = 0, retained = 0
        WorkflowCanvasUpdateProbe.canvasBody = { canvas += 1 }
        WorkbenchCategoryUpdateProbe.retainedUpdate = { retained += 1 }
        defer { WorkflowCanvasUpdateProbe.canvasBody = nil; WorkbenchCategoryUpdateProbe.retainedUpdate = nil }
        // Exercise the production measurement callback while the outer host stays
        // fixed. This tests observation ownership, not desktop input or frame rate.
        for i in 1...16 {
            probe.onViewportSize(.init(clip: .init(width: measured.clip.width - CGFloat(i), height: measured.clip.height),
                surfaceWidth: measured.surfaceWidth - CGFloat(i)))
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }
        probe.onViewportSize(measured)
        try await host.waitForTestLayout { fitStates.contains(false) && fitStates.last == true }
        #expect(canvas == 0 && retained == 0)
        #expect(fitStates.contains(false) && fitStates.last == true,
            "Mismatched surface widths disable Fit; the final current measurement enables it again")
        #expect(controller.graph == graph && controller.canUndo == undo && controller.runs.isEmpty)
        #expect(await engine.calls == 0)
        print("VIEWPORT_MEASUREMENT callbacks=17 canvas=\(canvas) retained=\(retained)")
    }

    @Test func visibleInsertionPointUsesCurrentZoomAndScroll() {
        let offset = CGPoint(x: 120, y: 80)
        let container = CGSize(width: 500, height: 400)
        let translation = CGSize(width: 180, height: 260)
        func center(_ zoom: CGFloat) -> CGPoint {
            WorkflowCanvasViewportGeometry(graphSize: CGSize(width: 1400, height: 900),
                viewportSize: container, zoom: zoom, translation: translation)
                .visibleRawCenter(offset: offset)
        }
        #expect(center(0.5) == CGPoint(x: -440, y: -500))
        #expect(center(1) == CGPoint(x: -810, y: -780))
        #expect(abs(center(1.8).x + 974.4444) < 0.01)
        #expect(abs(center(1.8).y + 904.4444) < 0.01)
    }

    @Test func outputTransferRejectsOldScope() {
        let root = UUID(), graph = UUID(), node = UUID(), revision = UUID()
        let old = WorkflowCanvasTransfer.output(rootGraphID: root, bodyPath: [],
            graphID: graph, revision: revision, nodeID: node, port: "output")
        let current = WorkflowCanvasScope(rootGraphID: root, rootRevision: UUID(),
            graphID: graph, bodyPath: [])
        #expect(!old.matchesOutputScope(current))
    }

    @Test func connectionHitAreaExcludesBothPortCenters() {
        let source = WorkflowNode(operationID: "d.text.input", title: "source")
        let target = WorkflowNode(operationID: "d.text.output", title: "target")
        let connection = WorkflowConnection(sourceNode: source.id, targetNode: target.id)
        let graph = WorkflowGraph(nodes: [source, target], connections: [connection], layout: [
            .init(nodeID: source.id, x: 170, y: 200),
            .init(nodeID: target.id, x: 660, y: 240),
        ])
        let geometry = WorkflowGraphGeometry(graph: graph)
        let start = CGPoint(x: geometry.displayPosition(source.id).x + WorkflowCanvasLayoutPolicy.nodeWidth / 2,
                            y: geometry.displayPosition(source.id).y)
        let end = CGPoint(x: geometry.displayPosition(target.id).x - WorkflowCanvasLayoutPolicy.nodeWidth / 2,
                          y: geometry.displayPosition(target.id).y)
        let hit = WorkflowConnectionGeometry.hitPath(for: connection, geometry: geometry, portCenters: [:])
        #expect(!hit.cgPath.contains(start) && !hit.cgPath.contains(end))
        #expect(hit.boundingRect.width > 0)
        let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        #expect(hit.cgPath.contains(midpoint))
        let crossingPort = WorkflowPortIdentity(nodeID: UUID(), port: "third", input: true)
        let excludedPort = WorkflowConnectionGeometry.hitPath(for: connection, geometry: geometry,
            portCenters: [crossingPort: midpoint])
        #expect(!excludedPort.cgPath.contains(midpoint))
        let control = CGRect(x: midpoint.x - 15, y: midpoint.y - 15, width: 30, height: 30)
        let excludedControl = WorkflowConnectionGeometry.hitPath(for: connection, geometry: geometry,
            portCenters: [:], excluding: [control])
        #expect(!excludedControl.cgPath.contains(midpoint))
    }

    @Test func boundedWireCacheMatchesFullExclusionsAndInvalidatesNearbyChanges() {
        let graph = WorkflowExamples.text(), cache = WorkflowConnectionHitCache()
        let connection = graph.connections[0], geometry = WorkflowGraphGeometry(graph: graph)
        let source = WorkflowPortIdentity(nodeID: connection.sourceNode, port: connection.sourcePort, input: false)
        let target = WorkflowPortIdentity(nodeID: connection.targetNode, port: connection.targetPort, input: true)
        var ports: [WorkflowPortIdentity: CGPoint] = [source: CGPoint(x: 480, y: 180), target: CGPoint(x: 180, y: 260)]
        for i in 0..<100 { ports[.init(nodeID: UUID(), port: "far", input: true)] = CGPoint(x: 10_000 + i * 40, y: 10_000) }
        var controls = [CGRect(x: 290, y: 210, width: 20, height: 20)]
        func fullPath() -> Path {
            let ends = WorkflowConnectionGeometry.endpoints(for: connection, geometry: geometry, portCenters: ports)
            var path = WorkflowConnectionGeometry.path(for: connection, geometry: geometry, portCenters: ports)
                .strokedPath(StrokeStyle(lineWidth: 12, lineCap: .round))
            for point in Array(ports.values) + [ends.start, ends.end] {
                path = path.subtracting(Path(ellipseIn: CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24)))
            }
            for rect in controls { path = path.subtracting(Path(rect)) }
            return path
        }
        func compare() {
            let old = fullPath(), new = cache.path(for: connection, geometry: geometry, portCenters: ports, excluding: controls)
            for x in stride(from: 130, through: 550, by: 3) {
                for y in stride(from: 160, through: 280, by: 3) {
                    let point = CGPoint(x: x, y: y)
                    #expect(old.contains(point) == new.contains(point))
                }
            }
        }
        compare(); let initial = cache.builds
        let clock = ContinuousClock()
        let cold = clock.measure { for _ in 0..<36 { _ = fullPath() } }
        let warm = clock.measure { for _ in 0..<36 { _ = cache.path(for: connection, geometry: geometry, portCenters: ports, excluding: controls) } }
        #expect(cache.builds == initial)
        print("R15_WIRE repeats36 full=\(cold) cached=\(warm) builds=\(cache.builds - initial)")
        controls.append(CGRect(x: 50_000, y: 50_000, width: 30, height: 30)); compare()
        #expect(cache.builds == initial)
        controls.append(CGRect(x: 380, y: 195, width: 30, height: 30)); compare()
        #expect(cache.builds == initial + 1)
        ports[source] = CGPoint(x: 450, y: 190); compare()
        #expect(cache.builds == initial + 2)
        controls.removeAll(); compare()
        #expect(cache.builds == initial + 3)
    }

    @Test func mismatchNamesBothEndsAndRejectsInvalidRepairs() throws {
        let registry = WorkflowRegistry.standard
        func preview(_ kind: String) throws -> WorkflowNode {
            var node = try #require(registry.operation(WorkflowAssetContainer.previewID)).definition.makeNode()
            node.parameters["kind"] = .text(kind)
            return node
        }
        let source = try preview("audio"), target = try preview("text"), last = try preview("text")
        let edge = WorkflowConnection(sourceNode: source.id, targetNode: target.id)
        var graph = WorkflowGraph(nodes: [source, target, last])
        let scope = WorkflowCanvasScope(rootGraphID: graph.id, rootRevision: graph.revision, graphID: graph.id, bodyPath: [])
        func conflict() throws -> WorkflowWireMismatch {
            try #require(WorkflowWireMismatch(graph: graph, registry: registry, tools: [], scope: scope, edge: edge))
        }
        let offer = try conflict()
        #expect(offer.adjustment == .audio)
        #expect(offer.message(nil) == "这个容器现在只收文字，接进来的是音频。")
        #expect(offer.message(UILanguageStore(preferredLanguages: ["en"])) == "This container only accepts text. You connected audio.")
        graph.connections.append(.init(sourceNode: target.id, targetNode: last.id))
        #expect(try conflict().adjustment == nil)
        graph.nodes[1].parameters["kind"] = .text("auto")
        #expect(WorkflowCanvasConnectionPolicy.issue(graph: graph, registry: registry, tools: [],
            sourceNodeID: source.id, sourcePort: "output", targetNodeID: target.id, targetPort: "input") == .incompatibleKind)
    }

    @Test func connectionFailureNamesIncompatibleAndOccupiedInputs() throws {
        let source = WorkflowOperationDefinition(id: "fixture.source", title: "source", detail: "",
            inputs: [], outputs: [.init("text", "text", kinds: [.text]),
                                  .init("image", "image", kinds: [.image])])
        let target = WorkflowOperationDefinition(id: "fixture.target", title: "target", detail: "",
            inputs: [.init("input", "input", kinds: [.text])], outputs: [])
        let registry = try WorkflowRegistry(operations: [
            .init(definition: source, execute: { _, _ in throw DIssue("test only") }),
            .init(definition: target, execute: { _, _ in throw DIssue("test only") }),
        ])
        let a = source.makeNode(), b = target.makeNode(), c = source.makeNode()
        var graph = WorkflowGraph(nodes: [a, b, c])
        #expect(WorkflowCanvasConnectionPolicy.issue(graph: graph, registry: registry, tools: [],
            sourceNodeID: a.id, sourcePort: "image", targetNodeID: b.id, targetPort: "input") == .incompatibleKind)
        graph.connections = [.init(sourceNode: a.id, sourcePort: "text",
                                   targetNode: b.id, targetPort: "input")]
        #expect(WorkflowCanvasConnectionPolicy.issue(graph: graph, registry: registry, tools: [],
            sourceNodeID: a.id, sourcePort: "text", targetNodeID: b.id, targetPort: "input") == .duplicate)
        #expect(WorkflowCanvasConnectionPolicy.issue(graph: graph, registry: registry, tools: [],
            sourceNodeID: c.id, sourcePort: "text", targetNodeID: b.id, targetPort: "input") == .occupiedInput)
    }
}
