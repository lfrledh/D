import AppKit
import DInference
@testable import DWorkbench
import SwiftUI
import Testing
@testable import UI

private actor LayoutNoInference: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw WorkflowIssue("Layout fixtures must not execute")
    }
}

@Suite(.serialized) @MainActor struct WorkflowApprovedLayoutTests {
    @Test(arguments: ["resume", "stop", "choose"])
    func pausedBatchDockUsesExactStageAndPreservesCompletedPrefix(action: String) async throws {
        try await exercisePausedBatchDock(action: action, native: false)
    }

    // Native hosting is an explicit companion check. Keep its key-window and
    // actual button assertions intact; a headless/blocked run is not a pass.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_UI_NATIVE_DOCK_TEST"] == "1"), arguments: ["resume", "stop", "choose"])
    func nativePausedBatchDockButtons(action: String) async throws {
        try await exercisePausedBatchDock(action: action, native: true)
    }

    private func exercisePausedBatchDock(action: String, native: Bool) async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("paused-dock-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Batch.dproject"), name: "Synthetic paused batch")
        let session = WorkbenchSession(engine: LayoutNoInference(), backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let c = WorkflowController(services: WorkflowServices(store: store, session: session,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
        await c.load()
        var input = try #require(c.registry.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("frozen prefix"))
        let graph = WorkflowGraph(name: "Paused fixture", nodes: [input])
        let archive = try #require(try await store.workflowState().archive)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision)
        await c.load()
        func stage() async throws -> UUID {
            let id = try await c.createBatchStage(selection: .through(input.id), pins: [], repetitions: 2,
                expectedGraphID: graph.id, expectedRevision: graph.revision)
            let first = try #require(c.batchStages.first { $0.id == id }?.attempts.first?.runID)
            c.beforeHistorySave = { if c.runs.first(where: { $0.id == first })?.status == .completed { c.pause() } }
            await c.runBatchStage(id)
            try #require(c.batchStages.first { $0.id == id }?.attempts.map(\.state) == [.completed, .queued])
            return id
        }
        let firstStage = try await stage(), prefix = c.runs[0]
        if action == "choose" { _ = try await stage() }
        c.beforeHistorySave = {}
        let before = c.runs, stages = c.batchStages
        #expect(WorkflowDockRecovery.pausedQueues(c).count == (action == "choose" ? 2 : 1))
        var recordsOpened = 0
        if native {
        let host = NSHostingView(rootView: AnyView(WorkflowCanvasView(controller: c, onTextModel: {}, onImageModel: {}, onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .environment(\.dLanguageStore, UILanguageStore(preferredLanguages: ["en"]))))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        let application = NSApplication.shared, oldPolicy = NSApplication.shared.activationPolicy()
        application.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); application.activate(ignoringOtherApps: true)
        defer { window.contentView = nil; window.close(); application.setActivationPolicy(oldPolicy) }
        func controls() -> [any NSAccessibilityProtocol] {
            var pending: [NSObject] = [host], seen = Set<ObjectIdentifier>(), result: [any NSAccessibilityProtocol] = []
            while let object = pending.popLast(), seen.count < 4000 {
                guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
                if let element = object as? any NSAccessibilityProtocol {
                    if element.accessibilityRole() == .button { result.append(element) }
                    pending += (element.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
                }
                if let view = object as? NSView { pending += view.subviews }
            }
            return result
        }
        func settle() async throws { for _ in 0..<12 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) } }
        try await settle()
        try #require(window.isVisible && window.isKeyWindow && host.window === window,
            "Dock controls require a visible key test window before interpreting AX results")
        let labels = controls().compactMap { $0.accessibilityLabel() }
        if action != "choose" {
            #expect(labels.contains("Resume") && labels.contains("Stop"), "The actual dock must not fall back to Run for a paused batch")
        }
        host.rootView = AnyView(WorkflowPausedBatchControls(controller: c) { recordsOpened += 1 }
            .frame(width: 112, height: 32).environment(\.dLanguageStore, UILanguageStore(preferredLanguages: ["en"])))
        try await settle()
        let button = try #require(controls().first { $0.accessibilityIdentifier() == "workflow-batch-" + action })
        #expect(HostingControlClick.send(to: button, in: host))
        } else {
            let queues = WorkflowDockRecovery.pausedQueues(c)
            if queues.count == 1, let id = queues.first?.id {
                if action == "resume" { await c.runBatchStage(id) }
                else { await c.stopBatchQueue(id) }
            } else { recordsOpened += 1 }
        }
        for _ in 0..<200 {
            if action == "choose" ? recordsOpened == 1 : (c.batchStages[0].state != .paused && !c.isRunning) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if action == "choose" { #expect(recordsOpened == 1 && c.runs == before && c.batchStages == stages) }
        else {
            #expect(c.batchStages[0].id == firstStage)
            #expect(c.batchStages[0].attempts.map(\.state) == (action == "resume" ? [.completed, .completed] : [.completed, .cancelled]))
            #expect(c.runs[0] == prefix, "Completed prefix and its proof cannot be rewritten")
        }
        let saved = c.batchStages
        try await c.close(); try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive?.batchStages == saved)
        try await cold.close()
    }

    @Test(arguments: [WorkflowCanvasTool.pointer, .hand])
    func renderedNodeDragKeepsCameraAndCommitsOnlyOnRelease(tool: WorkflowCanvasTool) async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("node-routing-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Drag.dproject"), name: "Synthetic drag")
        let session = WorkbenchSession(engine: LayoutNoInference(), backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: session,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
        await controller.load(); controller.addBlankGraph(name: "Drag fixture")
        controller.addNode(operationID: "d.text.input", x: 240, y: 200)
        controller.addNode(operationID: "d.text.input", x: 620, y: 200)
        let window = LayoutDragWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EmptyView())); window.contentView = host
        defer { window.contentView = nil; window.close() }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func settle() async throws {
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        for zoom: CGFloat in [1, 1.5] {
            let original = try #require(controller.graph), node = try #require(original.nodes.first)
            host.rootView = AnyView(LayoutDragSurface(controller: controller, zoom: zoom, tool: tool))
            try await settle()
            let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
            let scroll = try #require(probe.enclosingScrollView), clip = scroll.contentView
            let plate = try #require(descendants(host).compactMap { $0 as? WorkflowNodePlateView }.min { $0.convert(.zero, to: host).x < $1.convert(.zero, to: host).x })
            plate.scrollToVisible(plate.bounds); try await settle()
            // Check the drawn plate during a native resize before queued SwiftUI
            // measurement tasks settle, then again after that transition.
            func verifyDrawnHit() throws {
                for (local, expected) in [
                    (CGPoint(x: plate.bounds.midX, y: 10 * zoom), WorkflowCanvasPointerTarget.node(node.id)),
                    (CGPoint(x: plate.bounds.midX, y: plate.bounds.maxY + 30 * zoom), .blank)
                ] {
                    let native = plate.convert(local, to: clip)
                    let point = CGPoint(x: native.x - clip.bounds.minX,
                        y: clip.isFlipped ? native.y - clip.bounds.minY : clip.bounds.maxY - native.y)
                    #expect(probe.pointerTarget(point, clip.bounds.origin, clip.bounds.size) == expected,
                        "Actual visible plate must govern hits during window resize")
                }
            }
            for size in [CGSize(width: 1400, height: 900), CGSize(width: 1200, height: 800)] {
                window.setContentSize(size); host.layoutSubtreeIfNeeded()
                try verifyDrawnHit()
                try await settle(); try verifyDrawnHit()
            }
            #if DEBUG
            // A cursor-only press/release must not rebuild graph/card content.
            // Exercise the actual callback, with both SwiftUI tools and zooms.
            do {
                var surfaceBodies = 0, cardBodies = 0, menus = 0
                var cursorStates: [Bool] = []
                let oldSurface = WorkflowCanvasUpdateProbe.surfaceBody
                let oldCard = WorkflowCanvasUpdateProbe.nodeBody
                let oldMenu = WorkflowCanvasUpdateProbe.nodeMenuBuild
                let oldCursor = WorkflowCanvasUpdateProbe.handPointerStyle
                defer {
                    WorkflowCanvasUpdateProbe.surfaceBody = oldSurface
                    WorkflowCanvasUpdateProbe.nodeBody = oldCard
                    WorkflowCanvasUpdateProbe.nodeMenuBuild = oldMenu
                    WorkflowCanvasUpdateProbe.handPointerStyle = oldCursor
                }
                WorkflowCanvasUpdateProbe.surfaceBody = { surfaceBodies += 1 }
                WorkflowCanvasUpdateProbe.nodeBody = { _ in cardBodies += 1 }
                WorkflowCanvasUpdateProbe.nodeMenuBuild = { _ in menus += 1 }
                WorkflowCanvasUpdateProbe.handPointerStyle = { activeTool, pressed in
                    #expect(activeTool == tool)
                    cursorStates.append(pressed)
                }
                let plateOrigin = plate.convert(CGPoint.zero, to: host)
                let ports = descendants(host).compactMap { $0 as? WorkflowPortDragView }
                let cameraBeforeCursor = clip.bounds.origin
                let selection = controller.selectedNodeID
                let selections = controller.selectedNodeIDs
                let responder = window.firstResponder
                for pressed in [true, false, true, false] {
                    cursorStates = []
                    probe.onHandPressedChanged(pressed)
                    try await settle()
                    if tool == .hand {
                        #expect(!cursorStates.isEmpty && cursorStates.allSatisfy { $0 == pressed },
                            "Keep the actual cursor leaf responding to each press/release")
                    }
                }
                print("HAND_PRESENTATION tool=\(tool) zoom=\(zoom) surface=\(surfaceBodies) cards=\(cardBodies) menus=\(menus)")
                #expect(surfaceBodies == 0 && cardBodies == 0 && menus == 0)
                #expect(controller.graph == original && plate.convert(CGPoint.zero, to: host) == plateOrigin)
                #expect(clip.bounds.origin == cameraBeforeCursor && controller.selectedNodeID == selection && controller.selectedNodeIDs == selections)
                #expect(window.firstResponder === responder)
                #expect(descendants(host).contains { $0 === plate })
                #expect(ports.allSatisfy { port in descendants(host).contains { $0 === port } })
            }
            #endif
            let start = plate.convert(CGPoint(x: plate.bounds.midX, y: 10 * zoom), to: nil)
            let end = CGPoint(x: start.x + 36 * zoom, y: start.y - 24 * zoom)
            let camera = clip.bounds.origin
            func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
                try #require(probe.routePointer(LayoutDragEvent(type: type, owner: window, point: point)))
            }
            try send(.leftMouseDown, start); try send(.leftMouseDragged, end)
            try await settle()
            #expect(controller.graph == original, "Continuous movement is local until release")
            #expect(clip.bounds.origin == camera, "Dragging a node cannot pan in either tool")
            try send(.leftMouseUp, end); try await settle()
            let moved = try #require(controller.graph)
            let oldPosition = try #require(original.layout.first { $0.nodeID == node.id })
            let newPosition = try #require(moved.layout.first { $0.nodeID == node.id })
            #expect(abs(newPosition.x - oldPosition.x - 36) < 0.01 && abs(newPosition.y - oldPosition.y - 24) < 0.01)
            #expect(moved.nodes == original.nodes && moved.connections == original.connections)
            #expect(moved.layout.filter { $0.nodeID != node.id } == original.layout.filter { $0.nodeID != node.id })
            #expect(clip.bounds.origin == camera && controller.runs.isEmpty)
            controller.undo(); #expect(controller.graph == original)
            controller.redo(); #expect(controller.graph == moved)
            controller.undo(); try await settle()
            try send(.leftMouseDown, start); try send(.leftMouseDragged, end)
            probe.cancelPointer(); try await settle()
            #expect(controller.graph == original && clip.bounds.origin == camera)

            // The opposite route remains tool-specific: blank hand drag pans;
            // blank pointer drag selects, without editing or panning the graph.
            clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip); try await settle()
            let blank = clip.convert(CGPoint(x: clip.bounds.minX + 100, y: clip.bounds.minY + 100), to: nil)
            let blankEnd = CGPoint(x: blank.x - 30, y: blank.y + 20)
            let before = clip.bounds.origin
            try send(.leftMouseDown, blank); try send(.leftMouseDragged, blankEnd); try send(.leftMouseUp, blankEnd)
            try await settle()
            #expect(controller.graph == original)
            if tool == .hand { #expect(clip.bounds.origin != before) }
            else { #expect(clip.bounds.origin == before) }
            probe.stopMonitoring()
        }
        controller.deactivateAfterClose(); try await store.close()
    }

    @Test func modelSpecificationRowsKeepActualPortsAlignedAtBothScales() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("model-spec-layout-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Models.dproject"), name: "Synthetic model specifications")
        let session = WorkbenchSession(engine: LayoutNoInference(), backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: session,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
        await controller.load(); controller.addBlankGraph(name: "Model fields")
        let profile = try #require(ExternalVideoExecutionProfile.allCases.first { $0.rawValue == "ltx-2.3-dev-q8-gemma3-q4-test-v1" })
        let operationID = WorkflowVideoRecipe(profile: profile).operationID
        controller.addNode(operationID: operationID, modelID: "video:" + profile.modelIdentity, x: 220, y: 200)
        controller.addNode(operationID: operationID, x: 620, y: 200) // Missing descriptor keeps both unknown values in the same subtitle.
        let graph = try #require(controller.graph); try #require(graph.nodes.count == 2)
        let geometry = WorkflowGraphGeometry(graph: graph, registry: controller.registry)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1600, height: 1100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EmptyView())); window.contentView = host
        host.frame = .init(x: 0, y: 0, width: 1600, height: 1100)
        defer { window.contentView = nil; window.close() }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        for locale in ["zh-Hans", "en"] {
            for zoom: CGFloat in [1, 1.5] {
                var anchors: [WorkflowPortIdentity: CGPoint] = [:]
                host.rootView = AnyView(WorkflowGraphSurface(controller: controller, graph: graph, zoom: .constant(zoom), tool: .constant(.pointer), navigationRequest: .constant(nil), viewportInteractionLocked: .constant(false), viewContext: .init(projectID: controller.projectID, rootGraphID: controller.rootGraph?.id, bodyPath: []), pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: false, onPlan: { _,_ in }, portCenterObserver: { anchors = $0 })
                    .environment(\.dLanguageStore, UILanguageStore(preferredLanguages: [locale]))
                    .id("\(locale)-\(zoom)"))
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
                let ports = descendants(host).compactMap { $0 as? WorkflowPortDragView }
                let plates = descendants(host).compactMap { $0 as? WorkflowNodePlateView }.sorted { $0.convert(.zero, to: host).x < $1.convert(.zero, to: host).x }
                try #require(plates.count == graph.nodes.count && !ports.isEmpty)
                for (index, node) in graph.nodes.enumerated() {
                    let plate = plates[index], position = geometry.displayPosition(node.id)
                    let nodePorts = ports.filter { $0.port?.nodeID == node.id }
                    try #require(!nodePorts.isEmpty)
                    for port in nodePorts {
                        let identity = try #require(port.port), anchor = try #require(anchors[identity])
                        let center = CGPoint(x: port.bounds.midX, y: port.bounds.midY)
                        let actual = port.convert(center, to: plate)
                        #expect(abs(actual.x / zoom - (identity.input ? 0 : 240)) < 1)
                        let definition = try #require(controller.registry.definition(for: node, tools: controller.tools))
                        let rows = identity.input ? definition.inputs : definition.outputs
                        let row = try #require(rows.firstIndex(where: { $0.id == identity.port }))
                        let expectedY = WorkflowNodePortLayout.firstCenter(collapsed: false) + CGFloat(row) * WorkflowNodePortLayout.rowHeight(collapsed: false)
                        #expect(abs(actual.y / zoom - expectedY) < 1)
                        #expect(actual.y < plate.bounds.maxY)
                        #expect(abs(anchor.x - (position.x - 120 + actual.x / zoom)) < 1)
                        #expect(abs(anchor.y - (position.y - WorkflowNodePortLayout.titleHeight / 2 + actual.y / zoom)) < 1)
                        #expect(port.hitTest(port.convert(center, to: port.superview)) === port)
                    }
                }
                #expect(controller.graph == graph && controller.runs.isEmpty)
            }
        }
        controller.deactivateAfterClose(); try await store.close()
    }

    @Test func compactPortsHaveRealAnchorsAndNonoverlappingNativeHits() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("approved-layout-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Layout.dproject"), name: "Synthetic layout")
        let counts = [(0,1),(1,1),(3,1),(1,3),(3,3)]
        let definitions = counts.enumerated().map { index, count in
            WorkflowOperationDefinition(id: "fixture.layout.\(index)", title: "Long 节点标题 \(index)", detail: "",
                inputs: (0..<count.0).map { .init("i\($0)", "非常长的输入名称 Long input \($0)", kinds: [.text]) },
                outputs: (0..<count.1).map { .init("o\($0)", "非常长的输出名称 Long output \($0)", kinds: [.text]) })
        }
        let registry = try WorkflowRegistry(operations: definitions.map { definition in
            .init(definition: definition, execute: { _,_ in throw WorkflowIssue("Never execute") })
        })
        let session = WorkbenchSession(engine: LayoutNoInference(), backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: session,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }), registry: registry)
        await controller.load()
        // UI-only definitions are never registered as product capabilities or
        // written through ProjectStore's standard production schema validator.
        controller.addBlankGraph(name: "Component fixture")
        for (index, definition) in definitions.enumerated() {
            controller.addNode(operationID: definition.id, x: 220 + Double(index) * 300, y: 200)
        }
        let graph = try #require(controller.graph), nodes = graph.nodes
        try #require(nodes.count == definitions.count)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 2700, height: 1100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EmptyView())); window.contentView = host
        host.frame = .init(x: 0, y: 0, width: 2700, height: 1100)
        defer { window.contentView = nil; window.close() }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        var measured: [UUID: CGSize] = [:]
        for collapsed in [false, true] {
            if collapsed { for node in nodes { controller.toggleCollapsed(node.id) } }
            for zoom: CGFloat in [1, 1.5] {
                host.rootView = AnyView(WorkflowGraphSurface(controller: controller, graph: controller.graph, zoom: .constant(zoom), tool: .constant(.pointer), navigationRequest: .constant(nil), viewportInteractionLocked: .constant(false), viewContext: .init(projectID: controller.projectID, rootGraphID: controller.rootGraph?.id, bodyPath: []), pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: false, onPlan: { _,_ in }, nodeSizeObserver: { measured[$0] = $1 }))
                for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
                let ports = descendants(host).compactMap { $0 as? WorkflowPortDragView }
                let plates = descendants(host).compactMap { $0 as? WorkflowNodePlateView }.sorted { $0.convert(CGPoint.zero, to: host).x < $1.convert(CGPoint.zero, to: host).x }
                try #require(plates.count == nodes.count)
                #expect(ports.count == counts.reduce(0) { $0 + $1.0 + $1.1 })
                for (index, node) in nodes.enumerated() {
                    let plate = plates[index]
                    #expect(abs(plate.bounds.width / zoom - 240) < 1)
                    let size = try #require(measured[node.id])
                    #expect(abs(size.width - 240) < 1 && abs(size.height - plate.bounds.height / zoom) < 1)
                    // Resolve a point from the actual rendered plate through the
                    // production target closure, not a synthetic .node target.
                    plate.scrollToVisible(plate.bounds)
                    host.layoutSubtreeIfNeeded()
                    let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
                    let clip = try #require(probe.enclosingScrollView?.contentView)
                    let native = plate.convert(CGPoint(x: plate.bounds.midX, y: 10 * zoom), to: clip)
                    let screen = CGPoint(x: native.x - clip.bounds.minX,
                        y: clip.isFlipped ? native.y - clip.bounds.minY : clip.bounds.maxY - native.y)
                    try #require(probe.pointerTarget(screen, clip.bounds.origin, clip.bounds.size) == .node(node.id),
                        "The visible card and the production pointer target must occupy the same coordinates")
                    let definition = definitions[index]
                    for input in [true, false] {
                        for (row, definition) in (input ? definition.inputs : definition.outputs).enumerated() {
                            let port = try #require(ports.first { $0.port == .init(nodeID: node.id, port: definition.id, input: input) })
                            // Bring each actual receiver into the hidden viewport. The
                            // canvas deliberately permits large margins around the graph.
                            port.scrollToVisible(port.bounds.insetBy(dx: -15, dy: -15))
                            host.layoutSubtreeIfNeeded()
                            let center = CGPoint(x: port.bounds.midX, y: port.bounds.midY)
                            let actual = port.convert(center, to: plate)
                            #expect(abs(actual.x / zoom - (input ? 0 : 240)) < 1)
                            #expect(abs(actual.y / zoom - (WorkflowNodePortLayout.firstCenter(collapsed: collapsed) + CGFloat(row) * WorkflowNodePortLayout.rowHeight(collapsed: collapsed))) < 1)
                            #expect(abs(port.bounds.height / zoom - (collapsed ? 16 : 22)) < 1)
                            for dx: CGFloat in [-8, 8] {
                                let local = CGPoint(x: center.x + dx * zoom, y: center.y)
                                #expect(port.hitTest(port.convert(local, to: port.superview)) === port)
                                let hostPoint = port.convert(local, to: host.superview)
                                let hit = host.hitTest(hostPoint)
                                try #require(hit.map(ObjectIdentifier.init) == ObjectIdentifier(port), Comment(rawValue: "Port host hit: " + String(describing: hit.map { type(of: $0) }) + "; node=\(index), collapsed=\(collapsed), zoom=\(zoom), dx=\(dx), point=\(hostPoint), host=\(host.frame)"))
                            }
                            #expect(port.hitTest(port.convert(.init(x: center.x, y: port.bounds.maxY + 0.5), to: port.superview)) == nil)
                        }
                    }
                }
            }
        }
        #expect(controller.graph?.nodes == graph.nodes && controller.runs.isEmpty)
        controller.deactivateAfterClose(); try await store.close()
    }

    @Test(arguments: [false, true])
    func internalTextMenuUsesCapturedActionsAndRejectsStaleOwner(temporary: Bool) async throws {
        let window = NSWindow(contentRect: .init(x: 0,y: 0,width: 500,height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = NSView(frame: .init(x: 20,y: 20,width: 100,height: 30)); window.contentView = anchor
        defer { window.contentView = nil; window.close() }
        var valid = true, temporaryCalls = 0, switches = 0
        func rows(_ mode: QuickTextPresentation) -> WorkbenchMenuRows {
            quickTextWorkspaceRows(presentation: mode, temporary: temporary, language: nil, enabled: true,
                current: { valid }, temporaryAction: { temporaryCalls += 1 }, switchAction: { switches += 1 })
        }
        let chat = rows(.chat)
        #expect(chat.items.count == 3 && chat.items[1].separator)
        #expect(chat.items[0].title == workflowText(nil, temporary ? "quick.textWorkspace.endTemporary" : "quick.textWorkspace.newTemporary"))
        #expect(rows(.single).items.count == 1)
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func open(_ items: WorkbenchMenuRows) throws -> WorkbenchPopupOverlay {
            try #require(WorkbenchPopupOverlay.present(from: anchor, contextID: "captured-text-owner", title: "Text",
                items: items.items, style: .init(owner: nil, palette: .defaultLight, strength: 0.55, drawsGlass: false, legacyFill: nil, readability: .init()), validContext: { true }))
        }
        let popup = try open(chat)
        let button = try #require(descendants(popup).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "chat-temporary-toggle" })
        button.performClick(nil); button.performClick(nil)
        await Task.yield(); try await Task.sleep(for: .milliseconds(20))
        #expect(temporaryCalls == 1 && switches == 0)
        for mode: QuickTextPresentation in [.chat, .single] {
            let forward = try open(rows(mode))
            let action = try #require(descendants(forward).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "text-presentation-switch" })
            action.performClick(nil); action.performClick(nil)
            await Task.yield(); try await Task.sleep(for: .milliseconds(20))
        }
        #expect(switches == 2)
        let second = try open(rows(.single))
        let back = try #require(descendants(second).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "text-presentation-switch" })
        valid = false; back.performClick(nil)
        await Task.yield(); try await Task.sleep(for: .milliseconds(20))
        #expect(temporaryCalls == 1 && switches == 2)
        second.cancel(restoreFocus: false)
    }

    @Test func approvedLayoutCopyUsesActualLanguageResources() throws {
        for locale in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
            #expect(language.text("workflow.dock.stopRemaining", fallback: "MISSING") == (locale == "en" ? "Cancel Remaining Tasks" : "取消剩余任务"))
            #expect(language.text("metadata.panel.workspace.singleNote", fallback: "MISSING") == (locale == "en" ? "Run only this node again, using the existing outputs you select as inputs." : "只重新运行这个节点，输入使用你选择的已有输出。"))
        }
    }

    @Test func runPanelsFitTheirCentralArea() {
        for width: CGFloat in [360, 384, 600, 1200] {
            #expect(WorkflowDockLayout.panelWidth(available: width) == min(440, width - 32))
            #expect(WorkflowDockLayout.panelWidth(available: width, settings: true) == min(360, width - 32))
        }
    }

}

// Component event qualification only; this is not OS input or native-frame evidence.
@MainActor private final class LayoutDragWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}
private final class LayoutDragEvent: NSEvent {
    let kind: NSEvent.EventType, owner: NSWindow, point: CGPoint
    @MainActor init(type: NSEvent.EventType, owner: NSWindow, point: CGPoint) {
        kind = type; self.owner = owner; self.point = point; super.init()
    }
    required init?(coder: NSCoder) { fatalError() }
    override var type: NSEvent.EventType { kind }
    override var window: NSWindow? { owner }
    override var locationInWindow: NSPoint { point }
}
@MainActor private struct LayoutDragSurface: View {
    let controller: WorkflowController
    let zoom: CGFloat
    let tool: WorkflowCanvasTool
    @State private var locked = false
    var body: some View {
        WorkflowGraphSurface(controller: controller, graph: controller.graph, zoom: .constant(zoom), tool: .constant(tool),
            navigationRequest: .constant(nil), viewportInteractionLocked: $locked,
            viewContext: .init(projectID: controller.projectID, rootGraphID: controller.rootGraph?.id, bodyPath: []),
            pendingConnection: .constant(nil), selectedConnectionID: .constant(nil), readOnly: false, onPlan: { _,_ in })
    }
}
