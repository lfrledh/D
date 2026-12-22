import AppKit
import SwiftUI
import Observation

@MainActor @Observable final class WorkflowCanvasPointerPresentation {
    var pressed = false
    var pressedNode: UUID?
}

enum WorkflowCanvasTool: String, CaseIterable {
    case pointer, hand
}

/// Application-only navigation preference, never a project or frozen request field.
struct WorkflowCanvasNavigationPreferences: Codable, Equatable {
    var version = 1
    var wheelSpeed = 1.0
    static let speedRange = 0.25...4.0
    var isValid: Bool { version == 1 && wheelSpeed.isFinite && Self.speedRange.contains(wheelSpeed) }
    var resolvedSpeed: CGFloat { isValid ? CGFloat(wheelSpeed) : 1 }
}

enum WorkflowCanvasWheelResponse {
    // AppKit reports discrete wheels in lines and precise wheels in points.
    // Keep the established precise response; one discrete unit is a 10% step.
    static func delta(_ event: NSEvent) -> CGFloat {
        event.hasPreciseScrollingDeltas ? event.scrollingDeltaY
            : event.scrollingDeltaY * CGFloat(log(1.1) / 0.015)
    }
    static func isHorizontalNavigation(_ event: NSEvent) -> Bool {
        event.hasPreciseScrollingDeltas && event.scrollingDeltaY == 0 && event.scrollingDeltaX != 0
    }
}

enum WorkflowCanvasViewportNavigationGate {
    static func allows(marqueeActive: Bool, interactionLocked: Bool,
                       nodeDragging: Bool, outputDragging: Bool) -> Bool {
        !marqueeActive && !interactionLocked && !nodeDragging && !outputDragging
    }
}

/// A view operation: the rectangle is measured in raw graph coordinates.
enum WorkflowCanvasFit {
    static func bounds(geometry: WorkflowGraphGeometry, sizes: [UUID: CGSize]) -> CGRect {
        // Use the same measured or configured plate bounds as the wires and hit tests.
        let frames = WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: sizes)
        var display = frames.values.reduce(CGRect.null) { $0.union($1) }
        for connection in geometry.graph.connections {
            let curve = WorkflowConnectionGeometry.path(for: connection, geometry: geometry,
                                                        portCenters: [:], nodeFrames: frames)
            // Use the curve extrema, not the off-curve Bezier control points.
            display = display.union(curve.cgPath.boundingBoxOfPath.insetBy(dx: -3, dy: -3))
        }
        return display.offsetBy(dx: -geometry.translation.width, dy: -geometry.translation.height)
    }

    static func view(for bounds: CGRect, clip: CGSize, visible: CGRect, margin: CGFloat = 28)
        -> (zoom: CGFloat, center: CGPoint)? {
        let area = visible.intersection(CGRect(origin: .zero, size: clip))
        guard !area.isEmpty, let fit = view(for: bounds, viewport: area.size, margin: margin) else { return nil }
        // Navigation targets the full clip's center. Offset in graph coordinates
        // so the cards themselves land at the center of the unobscured area.
        return (fit.zoom, CGPoint(
            x: fit.center.x + (clip.width / 2 - area.midX) / fit.zoom,
            y: fit.center.y + (clip.height / 2 - area.midY) / fit.zoom))
    }

    static func view(for bounds: CGRect, viewport: CGSize, margin: CGFloat = 28)
        -> (zoom: CGFloat, center: CGPoint)? {
        guard !bounds.isNull, bounds.width.isFinite, bounds.height.isFinite,
              bounds.midX.isFinite, bounds.midY.isFinite,
              viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return nil }
        let availableWidth = max(1, viewport.width - margin * 2)
        let availableHeight = max(1, viewport.height - margin * 2)
        let scale = min(1, min(availableWidth / max(bounds.width, 1),
                               availableHeight / max(bounds.height, 1)))
        guard scale.isFinite, scale > 0 else { return nil }
        return (scale,
                CGPoint(x: bounds.midX, y: bounds.midY))
    }
}

/// The native clip and enclosing surface are sampled together. Fit is visibly disabled
/// while the surface still has an old/intermediate panel width; no delayed fit is queued.
struct WorkflowCanvasViewportMeasurement: Equatable {
    let clip: CGSize
    let surfaceWidth: CGFloat
    func permitsFit(targetWidth: CGFloat) -> Bool {
        clip.width.isFinite && clip.height.isFinite && clip.width > 0 && clip.height > 0
            && targetWidth.isFinite && targetWidth > 0 && surfaceWidth.isFinite
            && abs(surfaceWidth - targetWidth) <= 0.5
    }
}

struct WorkflowCanvasNavigationRequest: Equatable {
    let id = UUID()
    /// Nil requests the current graph's content center.
    let rawCenter: CGPoint?
}

struct WorkflowCanvasPanSession: Equatable {
    private(set) var startOffset: CGPoint?
    private(set) var suppressBlankTap = false

    mutating func startIfNeeded(at offset: CGPoint) -> CGPoint {
        if startOffset == nil { startOffset = offset }
        suppressBlankTap = true
        return startOffset!
    }

    mutating func reset() {
        startOffset = nil
        suppressBlankTap = false
    }
}

/// The initial hit owns the complete mouse sequence; crossing a card cannot
/// turn a blank pan into a node move, or a node move into a pan.
enum WorkflowCanvasPointerTarget: Equatable {
    case control, node(UUID), blank
    // Observe the drag without stealing row clicks from the embedded list.
    case containerBody(UUID)

    var observesContainerRow: Bool {
        if case .containerBody = self { return true }
        return false
    }
}

struct WorkflowCanvasPointerUpdate {
    enum Phase { case began, changed, ended, cancelled, clicked }
    let phase: Phase
    let sessionID: UUID
    let target: WorkflowCanvasPointerTarget
    let startPoint: CGPoint
    let startOffset: CGPoint
    let viewport: CGSize
    let translation: CGSize
    let extendingSelection: Bool
}

/// Scroll observations are presentation bookkeeping, not reactive graph state.
/// Native panning publishes its final view once, including interrupted gestures.
final class WorkflowCanvasScrollTracking {
    var offset = CGPoint.zero
    var isPanning = false
    let wheelZoom = WorkflowCanvasWheelZoom()
}

/// Wheel events can arrive before SwiftUI lays out the preceding scale. Accumulate
/// from the requested view, then apply its offset only to the matching native layout.
/// No asynchronous scrollTo remains to overwrite a later pan or scrollbar action.
final class WorkflowCanvasWheelZoom {
    private struct Target {
        let scope: WorkflowCanvasScope
        let layout: WorkflowCanvasViewportGeometry
        let offset: CGPoint
    }
    private var pending: Target?
    private var requestedZoom: CGFloat?

    func offset(in layout: WorkflowCanvasViewportGeometry, scope: WorkflowCanvasScope) -> CGPoint? {
        guard let pending, pending.scope == scope, pending.layout == layout else { return nil }
        return pending.offset
    }

    func request(delta: CGFloat, mouse: CGPoint, nativeOffset: CGPoint,
                 layout: WorkflowCanvasViewportGeometry, scope: WorkflowCanvasScope) -> CGFloat {
        let currentOffset = offset(in: layout, scope: scope) ?? nativeOffset
        let next = layout.anchoredZoom(toward: layout.zoom * CGFloat(exp(Double(delta) * 0.015)),
                                     mouse: mouse, offset: currentOffset)
        guard next.zoom != layout.zoom else { return layout.zoom }
        let target = WorkflowCanvasViewportGeometry(graphSize: layout.graphSize,
            viewportSize: layout.viewportSize, zoom: next.zoom, translation: layout.translation)
        pending = Target(scope: scope, layout: target, offset: next.offset)
        requestedZoom = next.zoom
        return next.zoom
    }

    /// Cancelled wheels still own their scale change; it must not become a
    /// toolbar-style center zoom when its delayed onChange arrives.
    func consumeScaleChange(to zoom: CGFloat) -> Bool {
        let isWheel = requestedZoom == zoom
        requestedZoom = nil
        if !isWheel { cancel() }
        return isWheel
    }

    func cancel() { pending = nil }

    func takeReadyOffset(scope: WorkflowCanvasScope?, declaredLayout: WorkflowCanvasViewportGeometry?, contentSize: CGSize,
                         viewport: CGSize) -> CGPoint? {
        guard let pending, pending.scope == scope,
              pending.layout == declaredLayout,
              pending.layout.viewportSize == viewport,
              abs(contentSize.width - pending.layout.contentSize.width) <= 1,
              abs(contentSize.height - pending.layout.contentSize.height) <= 1 else { return nil }
        self.pending = nil
        return pending.offset
    }
}

/// Keep the raw camera across same-canvas origin changes. Only a matching
/// native layout may consume the correction, and a later navigation cancels it.
final class WorkflowCanvasLayoutAnchor {
    private struct Snapshot {
        let identity: WorkflowCanvasScopeIdentity
        let layout: WorkflowCanvasViewportGeometry
        let offset: CGPoint
    }
    private var ready: Snapshot?
    private var pending: Snapshot?
    private var declared: WorkflowCanvasViewportGeometry?
    func cancel() { ready = nil; pending = nil; declared = nil }
    func reconcile(scope: WorkflowCanvasScope?, layout: WorkflowCanvasViewportGeometry?,
                   contentSize: CGSize, viewport: CGSize, offset: CGPoint) -> CGPoint? {
        guard let scope, let layout else { cancel(); return nil }
        let previous = pending ?? ready
        if let previous, previous.identity != scope.identity || previous.layout.zoom != layout.zoom
            || previous.layout.viewportSize != layout.viewportSize { cancel() }
        if declared != layout {
            if let previous = pending ?? ready, previous.identity == scope.identity,
               previous.layout.translation != layout.translation {
                pending = Snapshot(identity: scope.identity, layout: layout,
                    offset: layout.centeredOffset(on: previous.layout.visibleRawCenter(offset: previous.offset)))
            } else if let pending {
                self.pending = Snapshot(identity: pending.identity, layout: layout, offset: pending.offset)
            }
            declared = layout
        }
        guard layout.viewportSize == viewport,
              abs(contentSize.width - layout.contentSize.width) <= 1,
              abs(contentSize.height - layout.contentSize.height) <= 1 else { return nil }
        if let pending {
            self.pending = nil; ready = pending
            return pending.offset
        }
        ready = Snapshot(identity: scope.identity, layout: layout, offset: offset)
        return nil
    }
}

/// The probe lives inside the graph's scroll content. The local monitor is active only while
/// that native view is mounted, and accepts events whose native hit path reaches its scroll view.
struct WorkflowCanvasViewportInput: NSViewRepresentable {
    typealias Coordinator = Void
    var tool: WorkflowCanvasTool = .pointer
    var onHandPressedChanged: (Bool) -> Void = { _ in }
    var onNodePressedChanged: (UUID?) -> Void = { _ in }
    var onRequestKeyboardFocus: () -> Void = {}
    var interactionScope: WorkflowCanvasScope? = nil
    var wheelZoom: WorkflowCanvasWheelZoom? = nil
    var navigationID: UUID? = nil
    var navigationCenter: CGPoint? = nil
    var onNavigationReached: (UUID, CGPoint, CGSize) -> Void = { _, _, _ in }
    var onNavigationTakeover: () -> Void = {}
    var wheelLayout: (CGSize) -> WorkflowCanvasViewportGeometry? = { _ in nil }
    var pointerTarget: (CGPoint, CGPoint, CGSize) -> WorkflowCanvasPointerTarget = { _, _, _ in .control }
    var onPointer: (WorkflowCanvasPointerUpdate) -> Void = { _ in }
    var onPan: (Bool, CGPoint, CGSize) -> Void = { _, _, _ in }
    var navigationAllowed: () -> Bool
    var allowsEvent: (_ point: CGPoint, _ offset: CGPoint, _ viewport: CGSize) -> Bool
    var onViewportSize: (WorkflowCanvasViewportMeasurement) -> Void
    var onWheel: (_ deltaY: CGFloat, _ point: CGPoint, _ offset: CGPoint, _ viewport: CGSize) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        if view.interactionScope != interactionScope { view.cancelPointer() }
        if view.navigationID != navigationID { view.layoutAnchor.cancel() }
        view.navigationID = navigationID
        view.navigationCenter = navigationCenter
        view.onNavigationReached = onNavigationReached
        view.onNavigationTakeover = onNavigationTakeover
        view.interactionScope = interactionScope
        view.wheelZoom = wheelZoom
        view.wheelLayout = wheelLayout
        view.onHandPressedChanged = onHandPressedChanged
        view.onNodePressedChanged = onNodePressedChanged
        view.onRequestKeyboardFocus = onRequestKeyboardFocus
        view.setTool(tool)
        view.pointerTarget = pointerTarget
        view.onPointer = onPointer
        view.onPan = onPan
        view.navigationAllowed = navigationAllowed
        view.allowsEvent = allowsEvent
        view.onViewportSize = onViewportSize
        view.onWheel = onWheel
        view.reportViewportSize()
    }

    final class ProbeView: NSView {
        var interactionScope: WorkflowCanvasScope? { didSet { if oldValue != interactionScope { wheelOwner = nil; wheelScrollOwner = nil } } }
        var wheelZoom: WorkflowCanvasWheelZoom?
        var navigationID: UUID?
        var navigationCenter: CGPoint?
        var onNavigationReached: (UUID, CGPoint, CGSize) -> Void = { _, _, _ in }
        var onNavigationTakeover: () -> Void = {}
        private var completedNavigationID: UUID?
        private var navigationQueued = false

        private func queueNavigation() {
            guard let id = navigationID, id != completedNavigationID, navigationCenter != nil,
                  !navigationQueued else { return }
            navigationQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.navigationQueued = false
                // Read the latest request: a newer graph may replace the queued
                // one before this turn. Never strand it behind a stale captured ID.
                guard let id = self.navigationID, self.completedNavigationID != id,
                      !self.isHiddenOrHasHiddenAncestor, let center = self.navigationCenter,
                      let scroll = self.enclosingScrollView, let document = scroll.documentView,
                      let layout = self.wheelLayout(scroll.contentView.bounds.size),
                      layout.viewportSize.width > 0, layout.viewportSize.height > 0,
                      abs(document.frame.width - layout.contentSize.width) < 1,
                      abs(document.frame.height - layout.contentSize.height) < 1 else { return }
                let clip = scroll.contentView
                var bounds = clip.bounds; bounds.origin = layout.centeredOffset(on: center)
                self.completedNavigationID = id // Own only this explicit request, never later gestures.
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(clip)
                self.onNavigationReached(id, clip.bounds.origin, clip.bounds.size)
            }
        }

        private func takeOverNavigation() {
            guard let id = navigationID, completedNavigationID != id else { return }
            completedNavigationID = id
            onNavigationTakeover()
        }
        let layoutAnchor = WorkflowCanvasLayoutAnchor()
        var wheelLayout: (CGSize) -> WorkflowCanvasViewportGeometry? = { _ in nil }
        var pointerTarget: (CGPoint, CGPoint, CGSize) -> WorkflowCanvasPointerTarget = { _, _, _ in .control }
        var onPointer: (WorkflowCanvasPointerUpdate) -> Void = { _ in }
        var onRequestKeyboardFocus: () -> Void = {}
        var onPan: (Bool, CGPoint, CGSize) -> Void = { _, _, _ in }
        private struct PointerSession {
            let id = UUID()
            let target: WorkflowCanvasPointerTarget
            let tool: WorkflowCanvasTool
            let windowStart: CGPoint
            let point: CGPoint
            let offset: CGPoint
            let viewport: CGSize
            let shift: Bool
            let pointer: (WorkflowCanvasPointerUpdate) -> Void
            let pan: (Bool, CGPoint, CGSize) -> Void
            let observesNodePress: Bool
            var lastOffset: CGPoint?
            var lastViewport: CGSize?
            var moved = false
            var translation = CGSize.zero
            func update(_ phase: WorkflowCanvasPointerUpdate.Phase) {
                pointer(WorkflowCanvasPointerUpdate(phase: phase, sessionID: id,
                    target: target, startPoint: point, startOffset: offset, viewport: viewport,
                    translation: translation, extendingSelection: shift))
            }
        }
        private var pointerSession: PointerSession?
        private enum WheelOwner { case canvas, foreign }
        private var wheelOwner: WheelOwner?
        private weak var wheelScrollOwner: NSScrollView?

        var navigationAllowed: () -> Bool = { false }
        var allowsEvent: (CGPoint, CGPoint, CGSize) -> Bool = { _, _, _ in false }
        var onViewportSize: (WorkflowCanvasViewportMeasurement) -> Void = { _ in }
        var onWheel: (CGFloat, CGPoint, CGPoint, CGSize) -> Void = { _, _, _, _ in }
        private var monitor: Any?
        private var resignObserver: NSObjectProtocol?
        private(set) var tool: WorkflowCanvasTool = .pointer
        private(set) var handPressed = false
        var onHandPressedChanged: (Bool) -> Void = { _ in }
        private var pressedNode: UUID?
        var onNodePressedChanged: (UUID?) -> Void = { _ in }

        private func setHandPressed(_ pressed: Bool) {
            guard handPressed != pressed else { return }
            handPressed = pressed
            onHandPressedChanged(pressed)
        }
        private func setPressedNode(_ node: UUID?) {
            guard pressedNode != node else { return }
            pressedNode = node
            onNodePressedChanged(node)
        }
        func setTool(_ next: WorkflowCanvasTool) {
            guard next != tool else { return }
            cancelPointer(); layoutAnchor.cancel(); tool = next
        }

        // Cursor appearance belongs to the actual SwiftUI hit surfaces. This
        // transparent event probe never installs rectangles or writes NSCursor;
        // doing so competes with the host's cursor reset during every zoom.
        // A stale graph's asynchronous callback can be discarded. Deliver once
        // to the new owner even when the native scroll view did not resize.
        private var reportedScope: WorkflowCanvasScope?
        private var reportedSize: WorkflowCanvasViewportMeasurement?
        private weak var observedScroll: NSScrollView?
        private weak var observedDocument: NSView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidHide() { super.viewDidHide(); cancelPointer(); layoutAnchor.cancel(); setHandPressed(false) }
        override func viewDidUnhide() { super.viewDidUnhide(); reportViewportSize() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            reportViewportSize()
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.cancelPointer(); self?.setHandPressed(false) }
                }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel,
                .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
                guard let self else { return event }
                if WorkbenchChildPanels.isPresented(on: self.window) { self.cancelPointer(); self.setHandPressed(false); return event }
                switch event.type {
                case .keyDown:
                    if event.keyCode == 53, self.pointerSession != nil {
                        self.cancelPointer(); return nil
                    }
                    return event
                case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                    return self.routePointer(event) ? nil : event
                default: break
                }
                if event.type == .scrollWheel { return self.routeWheel(event) ? nil : event }
                return event
            }
        }

        /// Uses native window deltas, so moving/scrolling the document does not
        /// feed its own coordinate changes back into the gesture.
        @discardableResult
        func routePointer(_ event: NSEvent) -> Bool {
            if event.type == .leftMouseDown {
                // A new press ends an interrupted sequence before its old drag
                // lock can reject ownership of the new target (including controls).
                cancelPointer()
                if canvasHit(event) != nil { wheelZoom?.cancel(); layoutAnchor.cancel() }
                guard window?.isKeyWindow == true, navigationAllowed(),
                      let clip = enclosingScrollView?.contentView else { return false }
                let point = viewportPoint(event, in: clip)
                let proposed = pointerTarget(point, clip.bounds.origin, clip.bounds.size)
                guard let target = acceptedTarget(proposed, at: event) else { return false }
                let row = target.observesContainerRow
                takeOverNavigation()
                // Except for container rows this consumes the mouseDown before SwiftUI.
                // Focus the existing workspace boundary once, never the probe or
                // a control/text/port surface, and never on each drag/scroll tick.
                if !row { onRequestKeyboardFocus() }
                pointerSession = PointerSession(target: target, tool: tool,
                    windowStart: event.locationInWindow, point: point, offset: clip.bounds.origin,
                    viewport: clip.bounds.size, shift: event.modifierFlags.contains(.shift),
                    pointer: onPointer, pan: onPan, observesNodePress: !event.modifierFlags.contains(.control))
                if case .node(let id) = target, !event.modifierFlags.contains(.control) { setPressedNode(id) }
                setHandPressed(tool == .hand)
                return !row
            }
            guard var session = pointerSession else { return false }
            guard event.window === window, window?.isKeyWindow == true,
                  !isHiddenOrHasHiddenAncestor else { cancelPointer(); return true }
            session.translation = CGSize(width: event.locationInWindow.x - session.windowStart.x,
                                          height: session.windowStart.y - event.locationInWindow.y)
            if event.type == .leftMouseDragged {
                guard session.moved || hypot(session.translation.width, session.translation.height) >= 5 else {
                    if session.observesNodePress, case .node(let id) = session.target {
                        let inside: Bool
                        if let clip = enclosingScrollView?.contentView {
                            let proposed = pointerTarget(viewportPoint(event, in: clip), clip.bounds.origin, clip.bounds.size)
                            inside = acceptedTarget(proposed, at: event) == session.target
                        } else { inside = false }
                        setPressedNode(inside ? id : nil)
                    }
                    return !session.target.observesContainerRow
                }
                setPressedNode(nil)
                let began = !session.moved
                session.moved = true
                pointerSession = session
                if session.target == .blank, session.tool == .hand,
                   let scroll = enclosingScrollView {
                    if began { session.pan(true, session.offset, session.viewport) }
                    let clip = scroll.contentView
                    var rect = clip.bounds
                    rect.origin = CGPoint(x: session.offset.x - session.translation.width,
                                          y: session.offset.y - session.translation.height)
                    clip.scroll(to: clip.constrainBoundsRect(rect).origin)
                    scroll.reflectScrolledClipView(clip)
                    session.lastOffset = clip.bounds.origin
                    session.lastViewport = clip.bounds.size
                    pointerSession = session
                } else { session.update(began ? .began : .changed) }
            } else if event.type == .leftMouseUp {
                pointerSession = nil // Consume before controller mutations/revision changes.
                setPressedNode(nil)
                if session.target == .blank, session.tool == .hand {
                    if session.moved { finishPan(session) } else { session.update(.clicked) }
                } else if session.moved || !session.target.observesContainerRow {
                    session.update(session.moved ? .ended : .clicked)
                }
                setHandPressed(false)
            }
            return !session.target.observesContainerRow
        }

        private func viewportPoint(_ event: NSEvent, in clip: NSClipView) -> CGPoint {
            let location = clip.convert(event.locationInWindow, from: nil)
            return CGPoint(x: location.x - clip.bounds.minX,
                           y: clip.isFlipped ? location.y - clip.bounds.minY : clip.bounds.maxY - location.y)
        }

        private func finishPan(_ session: PointerSession) {
            session.pan(false, session.lastOffset ?? session.offset, session.lastViewport ?? session.viewport)
        }

        func cancelPointer() {
            wheelZoom?.cancel()
            setPressedNode(nil)
            guard let session = pointerSession else { return }
            pointerSession = nil
            if session.moved {
                if session.target == .blank, session.tool == .hand { finishPan(session) }
                else { session.update(.cancelled) }
            }
            setHandPressed(false)
        }

        func allowsViewportEvent(_ point: CGPoint, _ offset: CGPoint, _ viewport: CGSize) -> Bool {
            navigationAllowed() && allowsEvent(point, offset, viewport)
        }

        @discardableResult
        func dispatchWheel(_ delta: CGFloat, _ point: CGPoint, _ offset: CGPoint,
                           _ viewport: CGSize) -> Bool {
            guard navigationAllowed() else { return false }
            layoutAnchor.cancel()
            takeOverNavigation()
            onWheel(delta, point, offset, viewport)
            return true
        }



        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            reportViewportSize()
        }

        override func layout() {
            super.layout()
            reportViewportSize()
        }

        func reportViewportSize() {
            updateViewportObservation()
            guard let scroll = enclosingScrollView else { return }
            if scroll.scrollerStyle != .overlay || scroll.hasHorizontalScroller || scroll.hasVerticalScroller {
                scroll.scrollerStyle = .overlay
                scroll.hasHorizontalScroller = false; scroll.hasVerticalScroller = false
                scroll.tile() // Clear stale gutters once, never on each pan tick.
            }
            scroll.horizontalScrollElasticity = .none; scroll.verticalScrollElasticity = .none
            let measured = WorkflowCanvasViewportMeasurement(clip: scroll.contentView.bounds.size,
                                                              surfaceWidth: scroll.frame.width)
            if let reportedSize, reportedSize.clip != measured.clip { wheelZoom?.cancel(); layoutAnchor.cancel() }
            applyLayoutAnchor()
            applyWheelOffset()
            queueNavigation()
            guard measured.clip.width > 0, measured.clip.height > 0,
                  reportedSize != measured || reportedScope != interactionScope else { return }
            reportedScope = interactionScope
            reportedSize = measured
            onViewportSize(measured)
        }

        // The graph document can keep its size while its enclosing panel finishes
        // resizing. Observe the actual surface and clip instead of waiting for a
        // document layout that may never happen.
        private func updateViewportObservation() {
            let scroll = enclosingScrollView
            guard observedScroll !== scroll || observedDocument !== scroll?.documentView else { return }
            stopViewportObservation()
            layoutAnchor.cancel()
            guard let scroll else { return }
            observedScroll = scroll
            observedDocument = scroll.documentView
            scroll.postsFrameChangedNotifications = true
            scroll.contentView.postsBoundsChangedNotifications = true
            observedDocument?.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                name: NSView.frameDidChangeNotification, object: scroll)
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            if let observedDocument {
                NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                    name: NSView.frameDidChangeNotification, object: observedDocument)
            }
        }

        @objc private func viewportChanged(_ notification: Notification) { reportViewportSize() }

        private func stopViewportObservation() {
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
            observedScroll = nil
            observedDocument = nil
        }

        /// Establish canvas ownership before deciding whether a child owns scrolling.
        /// Native controls such as ports must not leak an unused wheel into the canvas.
        private func visibleCanvasScroll() -> NSScrollView? {
            guard let window, window.attachedSheet == nil, !WorkbenchChildPanels.isPresented(on: window),
                  !isHiddenOrHasHiddenAncestor,
                  let scroll = enclosingScrollView, !scroll.isHiddenOrHasHiddenAncestor else { return nil }
            var ancestor: NSView? = self
            while let current = ancestor {
                if current.alphaValue <= 0.01 || (current.layer?.opacity ?? 1) <= 0.01 { return nil }
                ancestor = current.superview
            }
            return scroll
        }

        private func canvasHit(_ event: NSEvent) -> NSView? {
            guard let window, event.window === window || event.windowNumber == window.windowNumber else { return nil }
            return canvasHit(at: event.locationInWindow)
        }
        private func canvasHit(at location: CGPoint) -> NSView? {
            guard let scroll = visibleCanvasScroll(), let hit = windowHit(at: location) else { return nil }
            var view: NSView? = hit
            while let current = view, current !== scroll { view = current.superview }
            return view === scroll ? hit : nil
        }

        private func windowHit(at location: CGPoint) -> NSView? {
            guard let content = window?.contentView else { return nil }
            // Menus are siblings of contentView to preserve the SwiftUI foreground.
            // Start at their shared presentation root so an obscured canvas cannot
            // acquire a click or wheel intended for the actual frontmost surface.
            let root = content.superview ?? content
            return root.hitTest(root.superview?.convert(location, from: nil) ?? location)
        }

        private func acceptedTarget(_ target: WorkflowCanvasPointerTarget, at event: NSEvent) -> WorkflowCanvasPointerTarget? {
            guard target != .control, let hit = canvasHit(event), let scroll = enclosingScrollView else { return nil }
            var nested = false
            var view: NSView? = hit
            while let current = view, current !== scroll {
                if current is NSControl || current is NSTextView || current is WorkflowPortDragView || current is WorkflowConnectionHitView { return nil }
                if current is NSScrollView { nested = true }
                view = current.superview
            }
            guard view === scroll else { return nil }
            // Only the embedded asset list owns its clicks. Keep normal node
            // selection on the surrounding captions and on empty containers.
            if nested { return target.observesContainerRow ? target : nil }
            if case .containerBody(let id) = target { return .node(id) }
            return target
        }

        @discardableResult
        func routeWheel(_ event: NSEvent) -> Bool {
            guard let scroll = visibleCanvasScroll(), let window,
                  event.window === window || event.windowNumber == window.windowNumber else { return false }
            return routeWheel(event, in: scroll, window: window, location: event.locationInWindow)
        }

        // Resolve the validated event once, then keep one owner for its gesture.
        private func routeWheel(_ event: NSEvent, in scroll: NSScrollView, window: NSWindow, location: CGPoint) -> Bool {
            guard self.window === window, visibleCanvasScroll() === scroll else { return false }
            let phased = !event.phase.isEmpty || !event.momentumPhase.isEmpty
            let begins = event.phase.contains(.began) || event.phase.contains(.mayBegin)
            if begins || !phased { wheelOwner = nil; wheelScrollOwner = nil }
            let hit = canvasHit(at: location)
            if wheelOwner == nil {
                var current: NSView? = hit ?? windowHit(at: location)
                var nested: NSScrollView?
                var ownsControl = false
                while let view = current, view !== scroll {
                    if let inner = view as? NSScrollView { nested = inner; break }
                    ownsControl = ownsControl || view is NSControl || view is NSTextView
                    current = view.superview
                }
                if hit != nil && nested == nil && !ownsControl {
                    wheelOwner = .canvas
                } else {
                    wheelOwner = .foreign; wheelScrollOwner = nested
                }
            }
            defer {
                if !phased || event.phase.contains(.cancelled) || event.momentumPhase.contains(.ended) {
                    wheelOwner = nil; wheelScrollOwner = nil
                }
            }
            if wheelOwner == .foreign {
                wheelZoom?.cancel()
                if let owner = wheelScrollOwner, owner !== scroll,
                   owner.window === window, !owner.isHiddenOrHasHiddenAncestor {
                    // Keep the same inner scroll owner through boundaries and inertia,
                    // including when it reaches an edge. Never chain into the canvas.
                    owner.scrollWheel(with: event)
                    return true
                }
                return hit != nil // A control's unused wheel must not bubble to the canvas.
            }
            guard pointerSession == nil, navigationAllowed() else { return true }
            let clip = scroll.contentView
            let location = clip.convert(location, from: nil)
            let point = CGPoint(x: location.x - clip.bounds.minX,
                y: clip.isFlipped ? location.y - clip.bounds.minY : clip.bounds.maxY - location.y)
            guard event.scrollingDeltaY != 0 else {
                // Preserve the existing precise trackpad horizontal route only.
                // Discrete mouse wheels are consumed even at a zoom limit or zero Y.
                if WorkflowCanvasWheelResponse.isHorizontalNavigation(event) {
                    wheelZoom?.cancel(); layoutAnchor.cancel(); takeOverNavigation()
                    scroll.scrollWheel(with: event) // Keep the initial canvas owner across regions.
                    return true
                }
                return true
            }
            _ = dispatchWheel(WorkflowCanvasWheelResponse.delta(event), point, clip.bounds.origin, clip.bounds.size)
            applyWheelOffset()
            return true
        }

        private func applyLayoutAnchor() {
            guard !isHiddenOrHasHiddenAncestor, let scroll = enclosingScrollView, let document = scroll.documentView else { layoutAnchor.cancel(); return }
            let clip = scroll.contentView
            guard let offset = layoutAnchor.reconcile(scope: interactionScope,
                layout: wheelLayout(clip.bounds.size), contentSize: document.frame.size,
                viewport: clip.bounds.size, offset: clip.bounds.origin) else { return }
            var bounds = clip.bounds; bounds.origin = offset
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func applyWheelOffset() {
            guard let scroll = visibleCanvasScroll() else { wheelZoom?.cancel(); return }
            guard let document = scroll.documentView,
                  let offset = wheelZoom?.takeReadyOffset(scope: interactionScope,
                      declaredLayout: wheelLayout(scroll.contentView.bounds.size),
                      contentSize: document.frame.size, viewport: scroll.contentView.bounds.size) else { return }
            let clip = scroll.contentView
            var bounds = clip.bounds
            bounds.origin = offset
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }

        func stopMonitoring() {
            layoutAnchor.cancel()
            wheelOwner = nil; wheelScrollOwner = nil
            cancelPointer()
            setHandPressed(false)
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }; resignObserver = nil
            stopViewportObservation()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: ()) {
        nsView.stopMonitoring()
    }
}

/// Screen pixels and raw graph coordinates stay distinct, including the scrollable edge space.
struct WorkflowCanvasViewportGeometry: Equatable {
    let graphSize: CGSize
    let viewportSize: CGSize
    let zoom: CGFloat
    let translation: CGSize

    // Keep the same raw edge region at every zoom. Its screen size is at least one viewport.
    var padding: CGSize {
        // Preserve the established edge space from 50% upward. Lower fit levels
        // still need one screen of padding to keep the fitted center reachable.
        let factor = max(1, zoom / 0.5)
        return CGSize(width: viewportSize.width * factor, height: viewportSize.height * factor)
    }
    var contentSize: CGSize {
        CGSize(width: max(graphSize.width * zoom, viewportSize.width) + 2 * padding.width,
               height: max(graphSize.height * zoom, viewportSize.height) + 2 * padding.height)
    }
    var unscaledGraphSize: CGSize {
        CGSize(width: max(graphSize.width, viewportSize.width / zoom),
               height: max(graphSize.height, viewportSize.height / zoom))
    }
    var unscaledPadding: CGSize {
        CGSize(width: padding.width / zoom, height: padding.height / zoom)
    }
    var centerRawPoint: CGPoint {
        CGPoint(x: graphSize.width / 2 - translation.width,
                y: graphSize.height / 2 - translation.height)
    }

    func rawPoint(screenPoint: CGPoint, offset: CGPoint) -> CGPoint {
        CGPoint(x: (screenPoint.x + offset.x - padding.width) / zoom - translation.width,
                y: (screenPoint.y + offset.y - padding.height) / zoom - translation.height)
    }

    func offset(rawPoint: CGPoint, at screenPoint: CGPoint) -> CGPoint {
        CGPoint(x: (rawPoint.x + translation.width) * zoom + padding.width - screenPoint.x,
                y: (rawPoint.y + translation.height) * zoom + padding.height - screenPoint.y)
    }

    func visibleRawCenter(offset: CGPoint) -> CGPoint {
        rawPoint(screenPoint: CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2),
                 offset: offset)
    }

    func centeredOffset(on rawPoint: CGPoint) -> CGPoint {
        offset(rawPoint: rawPoint,
               at: CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2))
    }

    func pannedOffset(from start: CGPoint, translation: CGSize) -> CGPoint {
        CGPoint(x: start.x - translation.width, y: start.y - translation.height)
    }

    /// Move only as far as the finite scroll surface can keep the raw point under the mouse.
    func anchoredZoom(toward requested: CGFloat, mouse: CGPoint, offset currentOffset: CGPoint)
        -> (zoom: CGFloat, offset: CGPoint) {
        let requested = WorkflowCanvasLayoutPolicy.clampedInteractiveZoom(requested, current: zoom)
        guard requested != zoom else { return (zoom, currentOffset) }
        let raw = rawPoint(screenPoint: mouse, offset: currentOffset)
        func candidate(_ scale: CGFloat) -> (zoom: CGFloat, offset: CGPoint, fits: Bool) {
            let next = WorkflowCanvasViewportGeometry(graphSize: graphSize, viewportSize: viewportSize,
                zoom: scale, translation: translation)
            let target = next.offset(rawPoint: raw, at: mouse)
            let maximum = CGPoint(x: next.contentSize.width - viewportSize.width,
                                  y: next.contentSize.height - viewportSize.height)
            return (scale, target,
                    target.x >= 0 && target.y >= 0 && target.x <= maximum.x && target.y <= maximum.y)
        }
        let final = candidate(requested)
        if final.fits { return (final.zoom, final.offset) }
        var accepted: CGFloat = 0
        var rejected: CGFloat = 1
        for _ in 0..<24 {
            let fraction = (accepted + rejected) / 2
            let step = candidate(zoom + (requested - zoom) * fraction)
            if step.fits { accepted = fraction } else { rejected = fraction }
        }
        let limited = candidate(zoom + (requested - zoom) * accepted)
        return limited.fits && abs(limited.zoom - zoom) > 0.00001
            ? (limited.zoom, limited.offset) : (zoom, currentOffset)
    }
}

#if DEBUG
@MainActor
enum WorkflowCanvasUpdateProbe {
    struct Workspace {
        let draftTarget:UUID?
        let open:(UUID,Int)->Void
        let target:(UUID)->Void
        let range:(Int)->Void
    }
    static var workspace:((Workspace)->Void)?
    static var canvasBody: (() -> Void)?
    static var fitReady: ((Bool) -> Void)?
    static var surfaceBody: (() -> Void)?
    static var handPointerStyle: ((WorkflowCanvasTool, Bool) -> Void)?
    static var containerProjection: ((UUID, TimeInterval) -> Void)?
    static var nodeBody: ((UUID) -> Void)?
    static var nodeMenuBuild: ((UUID) -> Void)?
    static var wireHitBuild: ((Double) -> Void)?
}
#endif
