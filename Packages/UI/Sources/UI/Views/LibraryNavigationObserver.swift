import AppKit
import SwiftUI

/// Observe input modality in the owning window. Never consume the event or
/// move logical focus when changing only the keyboard indication.
struct LibraryNavigationObserver: NSViewRepresentable {
    var update: (Bool) -> Void
    final class Marker: NSView {
        var monitor: Any?
        var update: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, !self.isHiddenOrHasHiddenAncestor else { return event }
                if event.type != .keyDown { self.update?(false) }
                else if event.keyCode == 48 && event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                    self.update?(true)
                }
                return event
            }
        }
        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ nsView: Marker, context: Context) { nsView.update = update }
    static func dismantleNSView(_ nsView: Marker, coordinator: ()) { nsView.detach(); nsView.update = nil }
}
