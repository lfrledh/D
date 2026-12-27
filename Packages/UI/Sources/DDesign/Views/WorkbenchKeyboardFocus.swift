import AppKit
import SwiftUI

/// One non-interactive outline for the actual responder in each D window.
/// A container's SwiftUI focus can be inherited by every button it hosts.
/// Read the focused element only on keyboard traversal, never on every layout.
@MainActor package final class WorkbenchKeyboardFocus: NSObject {
    private static let owners = NSMapTable<NSWindow, WorkbenchKeyboardFocus>.weakToWeakObjects()
    private weak var window: NSWindow?
    private var roots = 0
    private var monitor: Any?
    private var revision: UInt = 0
    private let rim = Rim()
    package var indicatorFrame: CGRect? { rim.superview == nil ? nil : rim.frame }

    private final class Rim: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            let box = bounds.insetBy(dx: 0.75, dy: 0.75)
            let radius = min(8, box.width / 2, box.height / 2)
            NSColor.labelColor.withAlphaComponent(0.50).setStroke()
            let border = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            border.lineWidth = 1.5
            border.stroke()
        }
    }

    package static func attach(to window: NSWindow) -> WorkbenchKeyboardFocus {
        let owner = owners.object(forKey: window) ?? WorkbenchKeyboardFocus(window)
        owners.setObject(owner, forKey: window)
        owner.roots += 1
        return owner
    }

    private init(_ window: NSWindow) {
        super.init()
        self.window = window
        rim.setAccessibilityElement(false)
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                     NSWindow.willStartLiveResizeNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(clear), name: name, object: window)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown,
                                                               .otherMouseDown, .scrollWheel]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type != .keyDown {
                if self.rim.superview != nil || event.type != .scrollWheel { self.clear() }
            } else if event.keyCode == 48 && event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                self.clear()
                let revision = self.revision
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.revision == revision else { return }
                    self.indicate()
                }
            } else if event.keyCode == 53 || (123...126).contains(event.keyCode) {
                // A menu or a roving list now owns the keyboard indication.
                self.clear()
            }
            return event
        }
    }

    package static func presentationChanged(on window: NSWindow) {
        owners.object(forKey: window)?.clear()
    }

    package func detach() {
        roots -= 1
        guard roots == 0 else { return }
        clear()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        NotificationCenter.default.removeObserver(self)
        if let window { Self.owners.removeObject(forKey: window) }
    }

    @objc private func clear() {
        revision &+= 1
        rim.removeFromSuperview()
    }

    private func indicate() {
        guard let window, window.isKeyWindow, let root = WorkbenchChildPanels.panelContainer(on: window),
              let view = window.firstResponder as? NSView, view.window === window else { return }
        var element = view
        if let text = view as? NSTextView {
            if text.isFieldEditor, let owner = text.delegate as? NSControl { element = owner }
            else if let scroll = text.enclosingScrollView { element = scroll }
        }
        if element is NSControl || element is NSScrollView { element.focusRingType = .none }
        view.focusRingType = .none
        var frame = element.convert(element.bounds.intersection(element.visibleRect), to: root)
        // Virtual SwiftUI controls share a hosting responder; AppKit exposes
        // their own screen bounds in this process without cross-app AX access.
        if !(element is NSControl || element is NSScrollView),
           let focused = view.accessibilityFocusedUIElement as? NSAccessibilityProtocol {
            let rect = window.convertFromScreen(focused.accessibilityFrame())
            frame = root.convert(rect, from: nil)
        }
        frame = frame.intersection(root.bounds)
        guard frame.width > 3, frame.height > 3, frame != root.bounds else { return }
        rim.frame = frame
        root.addSubview(rim, positioned: .above, relativeTo: nil)
        rim.needsDisplay = true
    }
}

package struct WorkbenchFocusAnchor: NSViewRepresentable {
    package final class Anchor: NSView {
        package var owner: WorkbenchKeyboardFocus?
        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            owner?.detach()
            owner = window.map { WorkbenchKeyboardFocus.attach(to: $0) }
        }
        package override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    package func makeNSView(context: Context) -> Anchor { Anchor() }
    package func updateNSView(_ nsView: Anchor, context: Context) {}
    package static func dismantleNSView(_ nsView: Anchor, coordinator: ()) {
        nsView.owner?.detach()
        nsView.owner = nil
    }
}
