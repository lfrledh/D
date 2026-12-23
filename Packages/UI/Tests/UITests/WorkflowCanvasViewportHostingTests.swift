import AppKit
import DInference
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

private actor ViewportNoInferenceEngine: InferenceEngine {
    private(set) var calls = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        calls += 1
        throw WorkflowIssue("Canvas navigation must not run inference")
    }
}

@MainActor private final class ViewportLayerVisibility: ObservableObject {
    @Published var quickVisible = false
}

@MainActor private final class ViewportFlippedDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor private final class ReceivingNavigationScrollView: NSScrollView {
    private(set) var receivedWheels = 0

    override func scrollWheel(with event: NSEvent) {
        receivedWheels += 1
        // The fixture wrapper supplies local window identity for the router.
        // AppKit's native scrolling machinery receives its original Quartz event.
        super.scrollWheel(with: (event as? FixtureWheel)?.base ?? event)
    }
}

@MainActor private struct ViewportDualLayerHost: View {
    @ObservedObject var visibility: ViewportLayerVisibility
    let canvas: WorkflowCanvasView
    @State private var quickValue = 0.5
    @State private var quickDraft = "draft"

    var body: some View {
        ZStack {
            VStack {
                TextField("Quick editor", text: $quickDraft)
                Slider(value: $quickValue)
                Button("Quick action") {}
            }
            .frame(width: 280)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.gray)
            .opacity(visibility.quickVisible ? 1 : 0)
            .allowsHitTesting(visibility.quickVisible)
            canvas.opacity(visibility.quickVisible ? 0 : 1)
                .allowsHitTesting(!visibility.quickVisible)
        }
    }
}

@Suite(.serialized) @MainActor
struct WorkflowCanvasViewportHostingTests {
    @Test func nodeMenuRunRangeUsesCapturedNodeAndExpiresWhenTheGraphChanges() async throws {
        let temporaryRoot = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let url = URL(fileURLWithPath: temporaryRoot).appendingPathComponent("menu-" + UUID().uuidString + ".dproject")
        let store = try await ProjectStore.create(at: url, name: "Menu")
        defer { try? FileManager.default.removeItem(at: url) }
        let runtime = WorkbenchSession(engine: ViewportNoInferenceEngine(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No model in menu test") },
            resolveImage: { throw WorkflowIssue("No model in menu test") })
        let controller = WorkflowController(services: services)
        await controller.load()
        controller.addExample("template")
        let graph = try #require(controller.graph), node = try #require(graph.nodes.first)
        let scope = WorkflowCanvasScope(rootGraphID: graph.id, rootRevision: graph.revision, graphID: graph.id,
            bodyPath: controller.bodyPath, projectID: controller.projectID, instanceID: controller.projectInstanceID)
        var invocations: [UUID] = []
        let menu = WorkflowNodeMenu(controller: controller, node: node, scope: scope,
            definition: controller.registry.definition(for: node, tools: controller.tools), readOnly: false, languageStore: nil,
            onPlan: { id, _ in invocations.append(id) }, onSetRunTarget: { _ in }, onPlanRange: { _,_ in },
            onViewResults: { _ in }, onQuickUse: nil, onInspect: { _ in }, onViewInternals: nil)
        let rows = menu.rows()
        let ids = rows.items.filter { !$0.separator }.map(\.id)
        #expect(ids.starts(with: ["node.properties", "node.results", "node.plan", "node.scope"]))
        #expect(ids.last == "node.delete")
        let range = try #require(rows.items.first { $0.id == "node.scope" })
        #expect(range.children.map(\.id) == ["node.through", "node.only", "node.from", "node.after"])
        let only = try #require(rows.accessibleLeaves.first { $0.id == "node.only" })
        #expect(only.enabled && only.isCurrent())
        only.action?()
        #expect(invocations == [node.id])
        controller.addBlankGraph()
        #expect(!only.isCurrent())
        only.action?()
        #expect(invocations == [node.id])
        try await store.close()
    }

    @Test(arguments: ["horizontal", "hidden-scrollers", "nested-scroll"])
    func nativeNavigationTakesOwnershipBeforePendingWheelLayout(kind: String) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = ReceivingNavigationScrollView(frame: .init(x: 0, y: 0, width: 600, height: 400))
        scroll.hasHorizontalScroller = true; scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy; scroll.autohidesScrollers = false
        let document = ViewportFlippedDocument(frame: .init(x: 0, y: 0, width: 3000, height: 2400))
        scroll.documentView = document
        window.contentView = scroll
        window.orderFront(nil)
        let probe = WorkflowCanvasViewportInput.ProbeView(frame: .init(x: 0, y: 0, width: 10, height: 10))
        document.addSubview(probe)
        scroll.layoutSubtreeIfNeeded()
        try #require(window.isVisible && probe.window === window && probe.enclosingScrollView === scroll,
                     "The component window and the production probe must be attached before input")
        let clip = scroll.contentView
        try #require(document.isFlipped && clip.isFlipped)
        let scope = WorkflowCanvasScope(rootGraphID: UUID(), rootRevision: UUID(), graphID: UUID(), bodyPath: [])
        let layout = WorkflowCanvasViewportGeometry(graphSize: .init(width: 1200, height: 900),
            viewportSize: clip.bounds.size, zoom: 1, translation: .zero)
        document.setFrameSize(layout.contentSize)
        clip.scroll(to: .init(x: 900, y: 700))
        scroll.reflectScrolledClipView(clip)
        probe.interactionScope = scope; probe.navigationAllowed = { true }
        probe.allowsEvent = { _, _, _ in true }
        let wheel = WorkflowCanvasWheelZoom()
        probe.wheelZoom = wheel
        let scale = wheel.request(delta: 8, mouse: .init(x: 100, y: 100), nativeOffset: clip.bounds.origin,
                                  layout: layout, scope: scope)
        let target = WorkflowCanvasViewportGeometry(graphSize: layout.graphSize, viewportSize: layout.viewportSize,
            zoom: scale, translation: layout.translation)
        probe.wheelLayout = { _ in target }
        try #require(wheel.offset(in: target, scope: scope) != nil)
        let originalCanvasOffset = clip.bounds.origin
        func verifyMovement(_ view: ReceivingNavigationScrollView, horizontal: Bool,
                            event: NSEvent) async throws {
            let clip = view.contentView, initial = view.contentView.bounds.origin
            var candidate = clip.bounds
            if horizontal { candidate.origin.x += 24 } else { candidate.origin.y += 24 }
            let possible = clip.constrainBoundsRect(candidate).origin
            try #require(horizontal ? possible.x > initial.x : possible.y > initial.y,
                         "The target clip must have room to scroll before routing")
            let prior = view.receivedWheels
            try #require(probe.routeWheel(event))
            try #require(view.receivedWheels == prior + 1, "The actual owner must receive the wheel exactly once")
            for _ in 0..<50 {
                if horizontal ? clip.bounds.origin.x != initial.x : clip.bounds.origin.y != initial.y { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Native scroll did not move. Initial \(initial), actual \(clip.bounds.origin), clip \(clip.bounds.size), content \(clip.documentRect.size), deltas \(event.scrollingDeltaX), \(event.scrollingDeltaY)")
        }
        func wheelEvent(at point: CGPoint, horizontal: Bool, owner: NSScrollView) throws -> NSEvent {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                wheelCount: 2, wheel1: horizontal ? 0 : -24, wheel2: horizontal ? -24 : 0, wheel3: 0))
            let positioned = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            cg.location = try #require(positioned.cgEvent).location
            let event = FixtureWheel(base: try #require(NSEvent(cgEvent: cg)), owner: window, point: point)
            try #require(event.type == .scrollWheel && event.windowNumber == window.windowNumber,
                         "The synthesized wheel must identify this window")
            try #require(abs(event.locationInWindow.x - point.x) < 1
                && abs(event.locationInWindow.y - point.y) < 1,
                "The synthesized wheel must preserve the requested location")
            try #require(horizontal ? event.scrollingDeltaX != 0 && event.scrollingDeltaY == 0
                                    : event.scrollingDeltaY != 0)
            let content = try #require(window.contentView)
            let hitPoint = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            var hit: NSView? = try #require(content.hitTest(hitPoint))
            while let current = hit, current !== owner { hit = current.superview }
            try #require(hit === owner, "The real hit chain must reach the expected scroll owner")
            return event
        }
        if kind == "hidden-scrollers" {
            probe.reportViewportSize()
            #expect(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller)
            // No scrollbar can take ownership: cancel the pending zoom explicitly.
            wheel.cancel()
        } else if kind == "nested-scroll" {
            let nested = ReceivingNavigationScrollView(frame: .init(x: clip.bounds.minX + 40, y: clip.bounds.minY + 40,
                                                  width: 160, height: 120))
            nested.hasVerticalScroller = true
            nested.documentView = ViewportFlippedDocument(frame: .init(x: 0, y: 0, width: 160, height: 900))
            document.addSubview(nested); nested.layoutSubtreeIfNeeded()
            nested.contentView.scroll(to: .init(x: 0, y: 300))
            let point = nested.convert(.init(x: 70, y: 60), to: nil)
            let event = try wheelEvent(at: point, horizontal: false, owner: nested)
            try await verifyMovement(nested, horizontal: false, event: event)
            #expect(clip.bounds.origin == originalCanvasOffset)
        } else {
            let point = clip.convert(.init(x: clip.bounds.minX + 100, y: clip.bounds.minY + 100), to: nil)
            let event = try wheelEvent(at: point, horizontal: true, owner: scroll)
            try await verifyMovement(scroll, horizontal: true, event: event)
        }
        #expect(wheel.offset(in: target, scope: scope) == nil)
        #expect(wheel.consumeScaleChange(to: scale))
        let handedOffOffset = clip.bounds.origin
        document.setFrameSize(target.contentSize)
        probe.reportViewportSize()
        #expect(clip.bounds.origin == handedOffOffset, "The late wheel layout cannot replay its old offset")
    }

    @Test func nativeWindowWheelAndMiddleClickStayInsideVisibleCanvas() async throws {
        let app = NSApplication.shared, activationPolicy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(activationPolicy) }
        let temporaryRoot = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: temporaryRoot)
            .appendingPathComponent("canvas-viewport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Viewport.dproject"), name: "Viewport")
        let engine = ViewportNoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No model in viewport test") },
            resolveImage: { throw WorkflowIssue("No model in viewport test") })
        let controller = WorkflowController(services: services)
        await controller.load()
        let asset = root.appendingPathComponent("source.txt")
        try Data("existing asset".utf8).write(to: asset)
        await controller.importLibraryFile(asset)
        #expect(controller.errorMessage == nil && !controller.availableAssets.isEmpty)
        let graphsBeforeTemplate = controller.graphs
        controller.addExample("template")
        let target = try #require(controller.graph?.nodes.last?.id)
        await controller.run(target: target, only: false)
        let existingCalls = await engine.calls
        #expect(!controller.runs.isEmpty && existingCalls == 0)
        let graphBefore = controller.graphs
        let assetsBefore = controller.availableAssets
        let runsBefore = controller.runs
        let undoBefore = controller.canUndo
        var observations: [WorkflowCanvasScrollObservation] = []
        var cardSizes: [UUID: CGSize] = [:]
        var portCenters: [WorkflowPortIdentity: CGPoint] = [:]
        var lockChanges: [Bool] = []
        let overlays = WorkbenchSidebarState(leading: false, trailing: false)
        let view = WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .testingOverlayState(overlays)
            .observingScroll { _, observation in observations.append(observation) }
            .observingNodeSizes { id, size in cardSizes[id] = size }
            .observingPortCenters { portCenters = $0 }
            .observingViewportLock { lockChanges.append($0) }
        let visibility = ViewportLayerVisibility()
        let host = NSHostingView(rootView: ViewportDualLayerHost(visibility: visibility, canvas: view))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 740),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        for _ in 0..<40 {
            if window.isVisible && window.isKeyWindow && host.window === window { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(window.isVisible && window.isKeyWindow && host.window === window)
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        var probe: WorkflowCanvasViewportInput.ProbeView?
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            probe = descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first
            if probe?.enclosingScrollView != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let marker = try #require(probe)
        let scroll = try #require(marker.enclosingScrollView)
        scroll.scrollerStyle = .legacy
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let clip = scroll.contentView
        let graph = try #require(controller.graph)
        let graphGeometry = WorkflowGraphGeometry(graph: graph, tools: controller.tools,
            registry: controller.registry)
        let viewport = clip.bounds.size
        try #require(viewport.width > 0 && viewport.height > 0)
        func selectTool(_ hand: Bool) async throws {
            func handControl() throws -> HostingControlClick.Element {
                let value = try #require(HostingControlClick.control("workflow-canvas-hand", in: host))
                try #require(value.role == .button)
                return value
            }
            let button = try handControl()
            #expect(button.label == "手形")
            if button.selected != hand {
                try #require(HostingControlClick.send(to: button, in: host))
            }
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                if try handControl().selected == hand { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let selected = try handControl().selected
            try #require(selected == hand)
        }
        try await selectTool(false)
        #expect(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller)
        #expect(scroll.scrollerStyle == .overlay)
        #expect(abs(viewport.width - scroll.bounds.width) < 1
            && abs(viewport.height - scroll.bounds.height) < 1,
                "The production canvas removes both legacy scrollbar gutters")
        #expect(observations.last?.containerSize == viewport)
        try #require(abs((try #require(observations.last)).zoom - 1) < 0.0001)
        let initialLayout = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
            viewportSize: viewport, zoom: 1, translation: graphGeometry.translation)
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            let target = initialLayout.centeredOffset(on: initialLayout.centerRawPoint)
            if abs(clip.bounds.origin.x - target.x) < 2 && abs(clip.bounds.origin.y - target.y) < 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let initialOffset = clip.bounds.origin
        let initialDocumentSize = try #require(scroll.documentView).frame.size
        let mouseInClip = CGPoint(x: viewport.width * 0.24, y: viewport.height * 0.67)
        func windowPoint(inClip point: CGPoint) -> CGPoint {
            clip.convert(CGPoint(x: clip.bounds.minX + point.x,
                y: clip.isFlipped ? clip.bounds.minY + point.y : clip.bounds.maxY - point.y), to: nil)
        }
        let mouseInWindow = windowPoint(inClip: mouseInClip)

        func dispatchQueued(_ event: NSEvent) throws {
            NSApplication.shared.postEvent(event, atStart: true)
            let queued = try #require(NSApplication.shared.nextEvent(matching: NSEvent.EventTypeMask(rawValue: UInt64(1) << event.type.rawValue),
                until: Date(timeIntervalSinceNow: 0.1), inMode: .default, dequeue: true))
            let stamp = event.cgEvent?.getIntegerValueField(.eventSourceUserData)
            let receivedStamp = queued.cgEvent?.getIntegerValueField(.eventSourceUserData)
            if let wheel = event as? FixtureWheel {
                let ownerNumber = Int64(wheel.owner.windowNumber)
                let point = wheel.base.cgEvent?.location
                let returnedPoint = queued.cgEvent?.location
                let samePoint: Bool
                if let point, let returnedPoint {
                    samePoint = abs(point.x - returnedPoint.x) < 1 && abs(point.y - returnedPoint.y) < 1
                } else { samePoint = false }
                let matches = queued.type == .scrollWheel && receivedStamp == stamp
                    && (stamp ?? 0) >> 32 == ownerNumber && (stamp ?? 0) & 0xffff_ffff != 0
                    && samePoint
                    && (queued.windowNumber == 0 || queued.windowNumber == wheel.owner.windowNumber)
                if !matches { NSApp.postEvent(queued, atStart: true) }
                try #require(matches,
                    "Wheel queue: target \(ownerNumber), returned \(queued.windowNumber), identity \(stamp ?? -1)/\(receivedStamp ?? -1), points \(String(describing: point))/\(String(describing: returnedPoint))")
                // AppKit's event queue may return a CG-backed NSEvent with no local
                // window number. Restore the same fixture owner after verifying its tag.
                NSApplication.shared.sendEvent(FixtureWheel(base: queued, owner: wheel.owner, point: wheel.point))
            } else {
                let matches = queued.type == event.type && queued.windowNumber == event.windowNumber
                    && queued.eventNumber == event.eventNumber
                if !matches { NSApp.postEvent(queued, atStart: true) }
                try #require(matches, "The mouse queue must return the fixture's original event")
                NSApplication.shared.sendEvent(queued)
            }
        }
        /// A mouse always releases what it pressed. SwiftUI ignores left clicks while
        /// another button is still down, so an unmatched press would disable every later one.
        func dispatchMiddleClick(_ down: NSEvent) async throws {
            try await dispatch(down)
            try await dispatch(#require(NSEvent.mouseEvent(with: .otherMouseUp, location: down.locationInWindow,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: down.eventNumber, clickCount: 1, pressure: 0)))
        }
        func dispatch(_ event: NSEvent) async throws {
            try dispatchQueued(event)
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        }
        var wheelSequence: Int64 = 0
        func wheel(at windowPoint: CGPoint, in target: NSWindow, delta: Int32,
                   units: CGScrollEventUnit = .pixel) throws -> NSEvent {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: units,
                wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            // The AppKit event queue materializes a new NSEvent from the CGEvent.
            // Set its window, location and identity on that underlying event as well.
            let positioned = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: windowPoint,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: target.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            cg.location = try #require(positioned.cgEvent).location
            // Mouse-only window fields read back zero for a scroll-wheel CGEvent.
            // Carry both the known target and the unique in-window sequence in
            // the supported user-data field, before posting to this process's queue.
            wheelSequence += 1
            try #require(target.windowNumber > 0 && wheelSequence <= Int64(UInt32.max))
            let identity = (Int64(target.windowNumber) << 32) | wheelSequence
            cg.setIntegerValueField(.eventSourceUserData, value: identity)
            try #require(cg.getIntegerValueField(.eventSourceUserData) == identity)
            let event = FixtureWheel(base: try #require(NSEvent(cgEvent: cg)), owner: target, point: windowPoint)
            try #require(event.windowNumber == target.windowNumber)
            try #require(abs(event.locationInWindow.x - windowPoint.x) < 1
                && abs(event.locationInWindow.y - windowPoint.y) < 1,
                "Wheel must enter the requested window coordinates")
            return event
        }
        var gestureIdentity = 1
        func left(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            if type == .leftMouseDown { gestureIdentity = Int.random(in: 1...Int(Int16.max)) }
            return try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: gestureIdentity, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let originalRaw = initialLayout.rawPoint(screenPoint: mouseInClip, offset: initialOffset)
        // An ordinary mouse burst arrives without a layout/scroll observation between ticks.
        for _ in 0..<4 { try dispatchQueued(wheel(at: mouseInWindow, in: window, delta: 1, units: .line)) }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(scroll.documentView?.frame.width != initialDocumentSize.width,
                "A real window wheel event must change the rendered canvas zoom")
        let zoomedSize = try #require(scroll.documentView).frame.size
        let zoomed = try #require(observations.last).zoom
        try #require(zoomed >= 0.5 && graphGeometry.size.width * zoomed >= viewport.width)
        let zoomedLayout = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
            viewportSize: viewport, zoom: zoomed, translation: graphGeometry.translation)
        let anchored = zoomedLayout.rawPoint(screenPoint: mouseInClip, offset: clip.bounds.origin)
        #expect(abs(anchored.x - originalRaw.x) < 3 && abs(anchored.y - originalRaw.y) < 3)

        let beforeOutside = clip.bounds.origin
        let beforeOutsideSize = try #require(scroll.documentView).frame.size
        let paneIDs = ["canvas-inspector-host", "canvas-library-host"]
        func paneViews(_ identifier: String) -> [NSView] {
            descendants(host).filter { $0.window === window && $0.accessibilityIdentifier() == identifier }
        }
        func isVisible(_ pane: NSView) -> Bool {
            !pane.isHiddenOrHasHiddenAncestor && pane.bounds.width > 0 && pane.bounds.height > 0
        }
        /// An opening pane is laid out first and takes input only once shown.
        func takesInput(_ pane: NSView) -> Bool {
            let point = pane.convert(CGPoint(x: pane.bounds.midX, y: pane.bounds.midY), to: nil)
            guard isVisible(pane), let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point) else { return false }
            return hit === pane || hit.isDescendant(of: pane)
        }
        func waitForPanes(_ requiredIDs: [String], open: Bool, takingInput: Bool = false) async throws {
            // The panel content becomes visible after the material's 0.55 s
            // transition and 0.08 s opening delay. Wait on both actual hosts.
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if requiredIDs.allSatisfy({ id in
                    let views = paneViews(id)
                    return !views.isEmpty && views.contains(where: { takingInput ? takesInput($0) : isVisible($0) }) == open
                }) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            let states = requiredIDs.map { id in paneViews(id).map { takingInput ? takesInput($0) : isVisible($0) } }
            try #require(states.allSatisfy { !$0.isEmpty && $0.contains(true) == open },
                         "Required expanded=\(open), actual \(states)")
        }
        overlays.leading = true; overlays.trailing = true
        try await waitForPanes(paneIDs, open: true, takingInput: true)
        #expect(clip.bounds.origin == beforeOutside && clip.bounds.size == viewport)
        for identifier in paneIDs {
            let pane = try #require(paneViews(identifier).first { isVisible($0) })
            let point = pane.convert(CGPoint(x: pane.bounds.midX, y: pane.bounds.midY), to: nil)
            let hit = try #require(host.hitTest(host.superview?.convert(point, from: nil) ?? point))
            try #require(hit === pane || hit.isDescendant(of: pane), "The actual floating pane owns this wheel location")
            try #require(hit !== scroll && !hit.isDescendant(of: scroll))
            try await dispatch(wheel(at: point, in: window, delta: 32))
            #expect(clip.bounds.origin == beforeOutside)
            #expect(scroll.documentView?.frame.size == beforeOutsideSize)
        }
        overlays.leading = false; overlays.trailing = false
        try await waitForPanes(paneIDs, open: false)
        #expect(clip.bounds.origin == beforeOutside && clip.bounds.size == viewport)

        let otherWindow = NSWindow(contentRect: window.frame, styleMask: [.titled],
            backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        try await dispatch(wheel(at: mouseInWindow, in: otherWindow, delta: 32))
        #expect(clip.bounds.origin == beforeOutside)
        #expect(scroll.documentView?.frame.size == beforeOutsideSize)

        let middle = try #require(NSEvent.mouseEvent(with: .otherMouseDown,
            location: mouseInWindow, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let beforeMiddle = clip.bounds.origin
        try await dispatchMiddleClick(middle)
        #expect(clip.bounds.origin == beforeMiddle, "Middle click no longer moves the viewport")
        #expect(scroll.documentView?.frame.size == zoomedSize, "Middle click keeps the zoom")

        // A non-scrolling SwiftUI card surface uses the same ordinary-wheel zoom route
        // as blank canvas. Genuine native editors and nested scroll views keep their owner.
        let cardNode = try #require(graph.nodes.first)
        let measuredCardSize = try #require(cardSizes[cardNode.id])
        let cardRaw = graphGeometry.rawPosition(cardNode.id)
        clip.scroll(to: zoomedLayout.centeredOffset(on: cardRaw))
        scroll.reflectScrolledClipView(clip)
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let cardDisplay = graphGeometry.displayPosition(cardNode.id)
        let cardCenter = CGPoint(
            x: (cardDisplay.x + zoomedLayout.unscaledPadding.width) * zoomed - clip.bounds.origin.x,
            y: (cardDisplay.y + zoomedLayout.unscaledPadding.height) * zoomed - clip.bounds.origin.y)
        let cardElement = try #require(HostingControlClick.control("workflow-node-" + cardNode.id.uuidString, in: host))
        let cardFrame = window.convertFromScreen(cardElement.frame)
        try #require(cardFrame.contains(windowPoint(inClip: cardCenter)),
                     "The geometric node center must belong to this actual rendered card")
        let plate = try #require(descendants(host).compactMap { $0 as? WorkflowNodePlateView }.first {
            $0.nodeID == cardNode.id
        })
        let plateFrame = plate.convert(plate.bounds, to: nil)
        try #require(abs(plateFrame.width / zoomed - measuredCardSize.width) < 1)
        let realPort = try #require(descendants(host).compactMap { $0 as? WorkflowPortDragView }.first {
            $0.port?.nodeID == cardNode.id
        })
        let portCenter = realPort.convert(CGPoint(x: realPort.bounds.midX, y: realPort.bounds.midY), to: nil)
        // Use the non-interactive center of this actual port row. Its edge receiver
        // and the selected-node toolbar outside the scroll view have different owners.
        let rowWindowPoint = CGPoint(x: plateFrame.midX, y: portCenter.y)
        try #require(plateFrame.contains(rowWindowPoint) && cardFrame.contains(rowWindowPoint))
        let rowInDocument = clip.convert(rowWindowPoint, from: nil)
        let rowInClip = CGPoint(x: rowInDocument.x - clip.bounds.minX,
            y: clip.isFlipped ? rowInDocument.y - clip.bounds.minY : clip.bounds.maxY - rowInDocument.y)
        try #require(CGRect(origin: .zero, size: clip.bounds.size).contains(rowInClip))
        let cardOffset = clip.bounds.origin
        for point in [rowInClip, cardCenter] {
            let eventLocation = windowPoint(inClip: point)
            var hit: NSView? = try #require(host.hitTest(host.superview?.convert(eventLocation, from: nil) ?? eventLocation))
            while let current = hit, current !== scroll {
                try #require(!(current is NSScrollView) && !(current is NSTextView) && !(current is NSControl),
                             "This node fixture must hit a non-scrolling surface, not an editor or native control")
                hit = current.superview
            }
            try #require(hit === scroll, "The rendered node point belongs to the canvas")
            let anchor = zoomedLayout.rawPoint(screenPoint: point, offset: clip.bounds.origin)
            try await dispatch(wheel(at: windowPoint(inClip: point), in: window, delta: 1, units: .line))
            let changedSize = try #require(scroll.documentView).frame.size
            #expect(changedSize != zoomedSize, "Ordinary wheel on a non-scrolling node zooms the canvas")
            let changedZoom = try #require(observations.last).zoom
            let changedLayout = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
                viewportSize: viewport, zoom: changedZoom,
                translation: graphGeometry.translation)
            let changedAnchor = changedLayout.rawPoint(screenPoint: point, offset: clip.bounds.origin)
            #expect(abs(changedAnchor.x - anchor.x) < 3 && abs(changedAnchor.y - anchor.y) < 3,
                    "Node wheel zoom preserves its anchor instead of adding native scrolling")
            try await dispatch(wheel(at: windowPoint(inClip: point), in: window, delta: -1, units: .line))
            let restoredSize = try #require(scroll.documentView).frame.size
            try #require(abs((try #require(observations.last)).zoom - zoomed) < 0.0001,
                         "The opposite wheel restores scale before reusing the card geometry")
            try #require(abs(restoredSize.width - zoomedSize.width) < 1 && abs(restoredSize.height - zoomedSize.height) < 1)
            #expect(abs(clip.bounds.origin.x - cardOffset.x) < 3 && abs(clip.bounds.origin.y - cardOffset.y) < 3)
        }

        // NSWindow coordinates increase upwards. Aim inside the measured title plate,
        // away from the centered title and from either edge port.
        let cardBackdrop = CGPoint(x: plateFrame.minX + plateFrame.width * 0.25,
                                   y: plateFrame.maxY - 24 * zoomed)
        try #require(plateFrame.contains(cardBackdrop))
        try await dispatch(left(.leftMouseDown, at: cardBackdrop))
        try await dispatch(left(.leftMouseDragged,
            at: CGPoint(x: cardBackdrop.x + 32, y: cardBackdrop.y + 14)))
        #expect(lockChanges.last == true, "A real card drag locks viewport zoom")
        let nodeDragSize = try #require(scroll.documentView).frame.size
        try await dispatch(wheel(at: mouseInWindow, in: window, delta: 24))
        #expect(scroll.documentView?.frame.size == nodeDragSize)
        controller.selectedGraphID = nil // cancel without committing a move or adding Undo
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        try await dispatch(left(.leftMouseUp, at: cardBackdrop))
        #expect(lockChanges.last == false && controller.graphs == graphBefore)
        controller.selectedGraphID = graph.id
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }

        let output = try #require(portCenters.first { !$0.key.input })
        let portNode = try #require(graph.nodes.first { $0.id == output.key.nodeID })
        let portZoom = try #require(observations.last).zoom
        let portLayout = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
            viewportSize: clip.bounds.size, zoom: portZoom, translation: graphGeometry.translation)
        clip.scroll(to: portLayout.centeredOffset(on: graphGeometry.rawPosition(portNode.id)))
        scroll.reflectScrolledClipView(clip)
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let portInClip = CGPoint(
            x: (output.value.x + portLayout.unscaledPadding.width) * portZoom - clip.bounds.origin.x,
            y: (output.value.y + portLayout.unscaledPadding.height) * portZoom - clip.bounds.origin.y)
        #expect(portInClip.x > 0 && portInClip.x < clip.bounds.width)
        #expect(portInClip.y > 0 && portInClip.y < clip.bounds.height)
        let portWindow = windowPoint(inClip: portInClip)
        try await dispatch(left(.leftMouseDown, at: portWindow))
        try await dispatch(left(.leftMouseDragged,
            at: CGPoint(x: portWindow.x + 28, y: portWindow.y + 12)))
        #expect(lockChanges.last == true, "A real output-port drag locks viewport zoom")
        let portDragSize = try #require(scroll.documentView).frame.size
        try await dispatch(wheel(at: mouseInWindow, in: window, delta: 24))
        #expect(scroll.documentView?.frame.size == portDragSize)
        controller.selectedGraphID = nil
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        try await dispatch(left(.leftMouseUp, at: portWindow))
        #expect(lockChanges.last == false && controller.graphs == graphBefore)
        controller.selectedGraphID = graph.id
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        // Middle click no longer recenters. Leave the port that was just dragged, so the
        // pointer is over blank canvas again whichever port the dictionary listed first.
        try await dispatchMiddleClick(middle)
        clip.scroll(to: portLayout.centeredOffset(on: portLayout.centerRawPoint))
        scroll.reflectScrolledClipView(clip)
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }

        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        var sheetDidEnd = false
        window.beginSheet(sheet) { _ in sheetDidEnd = true }
        #expect(window.attachedSheet === sheet)
        let sheetSize = try #require(scroll.documentView).frame.size
        try await dispatch(wheel(at: mouseInWindow, in: window, delta: 24))
        #expect(scroll.documentView?.frame.size == sheetSize)
        window.endSheet(sheet)
        for _ in 0..<150 {
            if sheetDidEnd && window.attachedSheet == nil && sheet.sheetParent == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(sheetDidEnd && window.attachedSheet == nil && sheet.sheetParent == nil,
                     "AppKit must finish dismissing the fixture sheet before it is closed")
        sheet.close()
        try await selectTool(true)

        let beforePan = clip.bounds.origin
        try await dispatch(left(.leftMouseDown, at: mouseInWindow))
        try await dispatch(left(.leftMouseDragged,
            at: CGPoint(x: mouseInWindow.x + 65, y: mouseInWindow.y + 48)))
        try await dispatch(left(.leftMouseUp,
            at: CGPoint(x: mouseInWindow.x + 65, y: mouseInWindow.y + 48)))
        #expect(abs(clip.bounds.origin.x - beforePan.x) > 10)
        #expect(abs(clip.bounds.origin.y - beforePan.y) > 10)

        // Both entries stay mounted. Quick's SwiftUI opacity and hit testing must prevent the
        // canvas's native local monitor from seeing events in the same window.
        visibility.quickVisible = true
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(descendants(host).contains { $0 is WorkflowCanvasViewportInput.ProbeView })
        let quickOffset = clip.bounds.origin
        let quickSize = try #require(scroll.documentView).frame.size
        try await dispatch(wheel(at: mouseInWindow, in: window, delta: 32))
        let quickMiddle = try #require(NSEvent.mouseEvent(with: .otherMouseDown,
            location: mouseInWindow, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 1))
        try await dispatchMiddleClick(quickMiddle)
        try await dispatch(wheel(at: CGPoint(x: window.frame.width / 2,
            y: window.frame.height / 2), in: window, delta: 32)) // Quick's virtual controls
        let quickEditor = try #require(descendants(host).compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "draft" })
        #expect(window.makeFirstResponder(quickEditor))
        let editorFrame = quickEditor.convert(quickEditor.bounds, to: nil)
        try await dispatch(wheel(at: CGPoint(x: editorFrame.midX, y: editorFrame.midY),
                                 in: window, delta: 32))
        #expect(clip.bounds.origin == quickOffset)
        #expect(scroll.documentView?.frame.size == quickSize)
        visibility.quickVisible = false
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let beforeReverse = observations.last
        let reverseZoom = try #require(observations.last).zoom
        try #require(clip.bounds.size == viewport && reverseZoom >= 0.5)
        let reverseLayout = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
            viewportSize: clip.bounds.size, zoom: reverseZoom, translation: graphGeometry.translation)
        let reverseAnchor = reverseLayout.rawPoint(screenPoint: mouseInClip, offset: clip.bounds.origin)
        for _ in 0..<4 { try dispatchQueued(wheel(at: mouseInWindow, in: window, delta: -4)) }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(scroll.documentView?.frame.size != quickSize,
                "The visible canvas must resume wheel zoom in the same window")
        let afterReverse = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
            viewportSize: clip.bounds.size,
            zoom: (try #require(observations.last)).zoom,
            translation: graphGeometry.translation)
        let keptReverse = afterReverse.rawPoint(screenPoint: mouseInClip, offset: clip.bounds.origin)
        #expect(abs(keptReverse.x - reverseAnchor.x) < 3 && abs(keptReverse.y - reverseAnchor.y) < 3)
        #expect(observations.last != beforeReverse)

        // A cancelled blank gesture must release its initial offset and permit the next click.
        let heldOffset = clip.bounds.origin
        try await dispatch(left(.leftMouseDown, at: mouseInWindow))
        try await dispatch(left(.leftMouseDragged,
            at: CGPoint(x: mouseInWindow.x - 40, y: mouseInWindow.y + 30)))
        #expect(clip.bounds.origin != heldOffset)
        controller.selectedGraphID = nil
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.graph == nil)
        try await dispatch(left(.leftMouseUp, at: mouseInWindow))
        controller.selectedGraphID = graph.id
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.graph?.id == graph.id)
        try await selectTool(false)
        controller.selectedNodeID = graph.nodes.first?.id
        #expect(controller.selectedNodeID != nil)
        try await dispatch(left(.leftMouseDown, at: mouseInWindow))
        try await dispatch(left(.leftMouseUp, at: mouseInWindow))
        #expect(controller.selectedNodeID == nil)
        try await selectTool(true)
        let freshPanOffset = clip.bounds.origin
        try await dispatch(left(.leftMouseDown, at: mouseInWindow))
        try await dispatch(left(.leftMouseDragged,
            at: CGPoint(x: mouseInWindow.x + 45, y: mouseInWindow.y - 35)))
        try await dispatch(left(.leftMouseUp,
            at: CGPoint(x: mouseInWindow.x + 45, y: mouseInWindow.y - 35)))
        #expect(abs(clip.bounds.origin.x - freshPanOffset.x) > 5)
        #expect(abs(clip.bounds.origin.y - freshPanOffset.y) > 5)

        controller.selectedGraphID = nil
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.graph == nil)
        let graphlessBeforePan = clip.bounds.origin
        try await dispatch(left(.leftMouseDown, at: mouseInWindow))
        try await dispatch(left(.leftMouseDragged,
            at: CGPoint(x: mouseInWindow.x - 35, y: mouseInWindow.y + 40)))
        try await dispatch(left(.leftMouseUp,
            at: CGPoint(x: mouseInWindow.x - 35, y: mouseInWindow.y + 40)))
        #expect(abs(clip.bounds.origin.x - graphlessBeforePan.x) > 5)
        #expect(abs(clip.bounds.origin.y - graphlessBeforePan.y) > 5)

        let graphlessSize = try #require(scroll.documentView).frame.size
        try await dispatch(wheel(at: mouseInWindow, in: window, delta: 24))
        #expect(scroll.documentView?.frame.size != graphlessSize)
        let graphlessZoomedSize = try #require(scroll.documentView).frame.size
        let graphlessMiddle = try #require(NSEvent.mouseEvent(with: .otherMouseDown,
            location: mouseInWindow, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 3, clickCount: 1, pressure: 1))
        let graphlessBeforeMiddle = clip.bounds.origin
        try await dispatchMiddleClick(graphlessMiddle)
        #expect(clip.bounds.origin == graphlessBeforeMiddle)
        #expect(scroll.documentView?.frame.size == graphlessZoomedSize)
        #expect(!HostingControlClick.contains("workflow-canvas-reset-view", in: host))
        #expect(controller.graph == nil && controller.graphs == graphBefore)
        #expect(!controller.canEditCanvas && !controller.canUndo,
                "With graphs present and none selected, editing and undo are unavailable")

        // The floating menu belongs to exactly one selected node. Opening it alone
        // preserves selection and configuration visibility; only Properties opens the inspector.
        controller.selectedGraphID = graph.id
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let restoredZoom = try #require(observations.last).zoom
        func nodeMenu(_ nodeID: UUID) throws -> HostingControlClick.Element {
            try #require(HostingControlClick.control("workflow-node-menu-" + nodeID.uuidString, in: host))
        }
        func selectAndRevealNode(_ nodeID: UUID) async throws {
            controller.selectedNodeIDs = []
            controller.selectedNodeID = nodeID
            let layout = WorkflowCanvasViewportGeometry(graphSize: graphGeometry.size,
                viewportSize: clip.bounds.size, zoom: restoredZoom, translation: graphGeometry.translation)
            clip.scroll(to: layout.centeredOffset(on: graphGeometry.rawPosition(nodeID)))
            scroll.reflectScrolledClipView(clip)
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        }
        let firstNode = try #require(graph.nodes.first)
        let secondNode = try #require(graph.nodes.last)
        try #require(firstNode.id != secondNode.id)
        func configurationHost() -> NSView? {
            descendants(host).first { $0.accessibilityIdentifier() == "workflow-preparation-configuration" }
        }
        func inspect(_ nodeID: UUID) async throws {
            try #require(controller.selectedNodeID == nodeID && controller.selectedNodeIDs.isEmpty)
            let visibleBefore = configurationHost().map { !$0.isHiddenOrHasHiddenAncestor } ?? false
            try #require(HostingControlClick.send(to: nodeMenu(nodeID), in: host))
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
            #expect(controller.selectedNodeID == nodeID && controller.selectedNodeIDs.isEmpty)
            #expect((configurationHost().map { !$0.isHiddenOrHasHiddenAncestor } ?? false) == visibleBefore,
                    "Opening the card menu alone does not change configuration")
            let presentationRoot = try #require(window.contentView?.superview)
            let properties = try #require(HostingControlClick.control("node.properties", in: presentationRoot))
            try #require(HostingControlClick.send(to: properties, in: presentationRoot))
            try await waitForPanes(["canvas-inspector-host", "workflow-preparation-configuration"], open: true)
            #expect(controller.selectedNodeID == nodeID)
            let visibleConfiguration = try #require(configurationHost())
            #expect(!visibleConfiguration.isHiddenOrHasHiddenAncestor)
            // Choosing a menu row ends on later passes; a click sent in the same instant is lost.
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        }
        try await selectAndRevealNode(firstNode.id)
        #expect(configurationHost().map { $0.isHiddenOrHasHiddenAncestor } ?? true,
                "Ordinary selection has not opened configuration")
        try await inspect(firstNode.id)
        #expect(HostingControlClick.contains("workflow-field-text", in: host))
        try await selectAndRevealNode(secondNode.id)
        #expect(!HostingControlClick.contains("workflow-node-menu-" + firstNode.id.uuidString, in: host))
        try await inspect(secondNode.id)
        let inspectorToggle = try #require(HostingControlClick.control("canvas-inspector-toggle", in: host))
        try #require(HostingControlClick.send(to: inspectorToggle, in: host))
        try await waitForPanes(["canvas-inspector-host", "workflow-preparation-configuration"], open: false)
        let hiddenConfiguration = try #require(configurationHost())
        #expect(hiddenConfiguration.isHiddenOrHasHiddenAncestor,
                "Closing the sidebar hides its retained configuration host")
        #expect(!observations.isEmpty)
        #expect(controller.graphs == graphBefore && controller.availableAssets == assetsBefore)
        #expect(controller.runs == runsBefore)
        try #require(undoBefore && controller.canUndo)
        // The template was the last real edit. Neither its view gestures nor
        // selecting no graph should have inserted a newer undo operation.
        controller.undo()
        #expect(controller.graphs == graphsBeforeTemplate)
        try #require(controller.canRedo)
        controller.redo()
        #expect(controller.graphs == graphBefore && controller.runs == runsBefore)
        #expect(await engine.calls == 0)
        try await controller.close()
        try await store.close()
    }
}
