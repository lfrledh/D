import AppKit
import SwiftUI

/// A drag owns a local candidate. Keyboard changes commit once per key action;
/// Escape and dismantling discard a drag without writing preferences.
package struct WorkbenchValueSlider: NSViewRepresentable {
    package let value: Double
    package let label: String
    package let preview: (Double?) -> Void
    package let commit: (Double) -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.chatDisplayPreferences) private var display
    @Environment(\.colorScheme) private var scheme
    package func makeNSView(context: Context) -> WorkbenchValueSliderView {
        let slider = WorkbenchValueSliderView()
        slider.focusRingType = .none
        slider.minValue = 0; slider.maxValue = 1; slider.target = slider; slider.action = #selector(WorkbenchValueSliderView.changed)
        return slider
    }
    package func updateNSView(_ slider: WorkbenchValueSliderView, context: Context) {
        slider.preview = preview; slider.commit = commit; slider.isEnabled = enabled
        slider.setAccessibilityLabel(label)
        slider.trackFillColor = NSColor(display.resolvedAppearance.palette(for: scheme).accentColor)
        if !slider.tracking { slider.doubleValue = value }
    }
    package static func dismantleNSView(_ slider: WorkbenchValueSliderView, coordinator: ()) { slider.cancelCandidate() }
}
package final class WorkbenchValueSliderView: NSSlider {
    package var preview: ((Double?) -> Void)?
    package var commit: ((Double) -> Void)?
    package private(set) var tracking = false
    private var original = 0.0
    private var cancelled = false
    package override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        original = doubleValue; tracking = true; cancelled = false
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.tracking else { return event }
            self.cancelCandidate(); return nil
        }
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            tracking = false
            let candidate = doubleValue
            preview?(nil)
            if cancelled { doubleValue = original }
            else if candidate != original { commit?(candidate) }
        }
        super.mouseDown(with: event)
    }
    @objc package func changed() {
        if tracking { if !cancelled { preview?(doubleValue) } }
        else { commit?(doubleValue) }
    }
    package func cancelCandidate() { if tracking { cancelled = true; doubleValue = original }; preview?(nil) }
}
