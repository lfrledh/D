import AppKit
import SwiftUI

/// A wire has a narrow native event surface, not its rectangular layout bounds.
/// Core Graphics supplies the same precise path after excluding port/control holes.
struct WorkflowConnectionReceiver: NSViewRepresentable {
    let path: CGPath
    let midpoint: CGPoint
    let canDisconnect: Bool
    let cutAvailable: Bool
    let label: String
    let disconnectTitle: String
    let identifier: String
    let onSelect: () -> Void
    let onDisconnect: () -> Void

    @Environment(\.workbenchMenuContext) private var menuContext
    @Environment(\.workbenchBackground) private var background
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    private var popupStyle: WorkbenchPopupStyle {
        .resolved(owner: background, preferences: preferences, scheme: scheme,
            reduceMotion: reduceMotion, reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
    }
    static func dismantleNSView(_ view: WorkflowConnectionHitView, coordinator: ()) { view.closePopup() }
    func makeNSView(context: Context) -> WorkflowConnectionHitView { WorkflowConnectionHitView() }
    func updateNSView(_ view: WorkflowConnectionHitView, context: Context) {
        view.updateGeometry(path: path, midpoint: midpoint, cutAvailable: cutAvailable)
        view.canDisconnect = canDisconnect
        view.onSelect = onSelect; view.onDisconnect = onDisconnect
        view.disconnectTitle = disconnectTitle
        view.updatePopup(context: menuContext + ":" + identifier, style: popupStyle)
        view.setAccessibilityElement(true); view.setAccessibilityRole(.button)
        view.setAccessibilityLabel(label); view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityCustomActions(canDisconnect ? [NSAccessibilityCustomAction(name: disconnectTitle) {
            onDisconnect(); return true
        }] : [])
    }
}

final class WorkflowConnectionHitView: NSView, WorkbenchScrollEventBoundary {
    var wirePath = CGMutablePath() as CGPath
    var midpoint = CGPoint.zero
    var canDisconnect = false
    var cutAvailable = true
    var disconnectTitle = "" // Assigned by the localized representable before interaction.
    var onSelect: () -> Void = {}
    var onDisconnect: () -> Void = {}
    private(set) var hovering = false
    private(set) var hoveringCut = false
    private var pressedAction: (cut: Bool, action: () -> Void)?
    private var popupContext = ""
    private var popupStyle: WorkbenchPopupStyle?
    private var popupAnchor: NSView?
    private weak var popup: WorkbenchPopupOverlay?
    func updatePopup(context: String, style: WorkbenchPopupStyle) {
        if popupContext != context || popupStyle?.owner !== style.owner { closePopup() }
        popupContext = context; popupStyle = style
        popup?.update(contextID: context, title: disconnectTitle, items: popupItems(context), style: style)
    }
    private func popupItems(_ context: String) -> [WorkbenchPopupItem] {
        [.init(id: "disconnect", title: disconnectTitle, symbol: "scissors", enabled: canDisconnect,
            isCurrent: { [weak self] in self?.popupContext == context && self?.canDisconnect == true }, action: onDisconnect)]
    }
    func closePopup() { popup?.cancel(restoreFocus: false); popupAnchor?.removeFromSuperview(); popupAnchor = nil }

    private var escapeMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var tracking: NSTrackingArea?
    func updateGeometry(path: CGPath, midpoint: CGPoint, cutAvailable: Bool) {
        if wirePath != path || self.midpoint != midpoint || self.cutAvailable != cutAvailable {
            clearHover(); cancelPress()
        }
        wirePath = path; self.midpoint = midpoint; self.cutAvailable = cutAvailable
    }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    private var cutRect: CGRect { CGRect(x: midpoint.x - 11, y: midpoint.y - 11, width: 22, height: 22) }
    private var cutPath: NSBezierPath { NSBezierPath(ovalIn: cutRect) }
    private func containsCut(_ point: CGPoint) -> Bool {
        hovering && canDisconnect && cutAvailable && cutPath.contains(point)
    }
    override func accessibilityFrame() -> NSRect {
        let bounds = wirePath.boundingBoxOfPath.intersection(visibleRect)
        guard !bounds.isEmpty, let window else { return .zero }
        return window.convertToScreen(convert(bounds, to: nil))
    }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window, !isHiddenOrHasHiddenAncestor else { return nil }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        guard visibleRect.contains(local), wirePath.contains(local) else { return nil }
        return self
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor else { return nil }
        let local = convert(point, from: superview)
        return containsCut(local) || wirePath.contains(local) ? self : nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // inVisibleRect follows clipping and zoom automatically. Reinstalling an
        // identical area on each viewport update needlessly rebuilds tracking.
        if let tracking, trackingAreas.contains(where: { $0 === tracking }) { return }
        let next = NSTrackingArea(rect: .zero,
            options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
            owner: self, userInfo: nil)
        addTrackingArea(next); tracking = next
    }
    override func mouseMoved(with event: NSEvent) { updateHover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { clearHover() }
    override func viewDidHide() { super.viewDidHide(); clearHover(); cancelPress(); closePopup() }
    func updateHover(at point: CGPoint) {
        let cut = containsCut(point)
        let next = cut || wirePath.contains(point)
        guard next != hovering || cut != hoveringCut else { return }
        hovering = next; hoveringCut = cut
        setNeedsDisplay(cutRect.insetBy(dx: -2, dy: -2))
    }
    private func clearHover() {
        hovering = false; hoveringCut = false
        setNeedsDisplay(cutRect.insetBy(dx: -2, dy: -2))
    }
    override func draw(_ dirtyRect: NSRect) {
        guard hovering && canDisconnect && cutAvailable else { return }
        let circle = cutPath
        (pressedAction?.cut == true ? NSColor.selectedControlColor : NSColor.windowBackgroundColor).setFill()
        circle.fill()
        NSColor.secondaryLabelColor.withAlphaComponent(0.5).setStroke(); circle.lineWidth = 1; circle.stroke()
        if hoveringCut, let image = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil) {
            let configured = image.withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) ?? image
            configured.draw(in: cutRect.insetBy(dx: 4, dy: 4), from: .zero, operation: .sourceOver,
                            fraction: 1, respectFlipped: true, hints: nil)
        } else {
            NSColor.labelColor.setFill()
            NSBezierPath(ovalIn: CGRect(x: midpoint.x - 2.5, y: midpoint.y - 2.5, width: 5, height: 5)).fill()
        }
    }
    override func mouseDown(with event: NSEvent) {
        guard window?.isKeyWindow == true else { return }
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        cancelPress()
        let cut = containsCut(convert(event.locationInWindow, from: nil))
        pressedAction = (cut, cut ? onDisconnect : onSelect)
        setNeedsDisplay(cutRect.insetBy(dx: -2, dy: -2))
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.pressedAction != nil, event.window === self.window, event.keyCode == 53 else { return event }
            self.cancelPress(); return nil
        }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
            object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelPress(); self?.clearHover() }
            }
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseUp(with event: NSEvent) {
        guard let pressed = pressedAction else { return }
        cancelPress() // Consume once before invoking a captured, scope-checked action.
        guard window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor else { return }
        let point = convert(event.locationInWindow, from: nil)
        if pressed.cut { if containsCut(point) { pressed.action() } }
        else if wirePath.contains(point) { pressed.action() }
    }
    private func cancelPress() {
        pressedAction = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }; escapeMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }; resignObserver = nil
        setNeedsDisplay(cutRect.insetBy(dx: -2, dy: -2))
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { cancelPress(); clearHover(); closePopup() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func rightMouseDown(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, wirePath.contains(convert(event.locationInWindow, from: nil)) else { return }
        guard let style = popupStyle else { return }
        closePopup()
        let point = convert(event.locationInWindow, from: nil)
        let anchor = NSView(frame: .init(x: point.x, y: point.y, width: 1, height: 1)); anchor.setAccessibilityElement(false)
        addSubview(anchor); popupAnchor = anchor
        let context = popupContext
        popup = WorkbenchPopupOverlay.present(from: anchor, contextID: context, title: disconnectTitle,
            items: popupItems(context), style: style, validContext: { [weak self] in
                guard let self else { return false }
                return self.window != nil && !self.isHiddenOrHasHiddenAncestor && self.popupContext == context
            }, didClose: { [weak self] in self?.popupAnchor?.removeFromSuperview(); self?.popupAnchor = nil; self?.popup = nil })
        if popup == nil { anchor.removeFromSuperview(); popupAnchor = nil }
    }
    override func accessibilityPerformPress() -> Bool { onSelect(); return true }
}
