import AppKit
import DInference
@testable import DWorkbench

actor LocalGlassNoInference: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw DIssue("Local glass fixture never submits inference")
    }
}

@MainActor final class TitlebarCoordinateHost: NSView {
    var flipsY = false
    override var isFlipped: Bool { flipsY }
}

@MainActor final class TitlebarLayoutWindow: NSWindow {
    var testLayout: CGRect?
    override var contentLayoutRect: NSRect { testLayout ?? super.contentLayoutRect }
}

@MainActor final class DeferredChromeWindow: NSWindow {
    var buttonsReady = true
    var replacements: [NSWindow.ButtonType: NSButton] = [:]
    override func standardWindowButton(_ type: NSWindow.ButtonType) -> NSButton? {
        guard buttonsReady else { return nil }
        return replacements[type] ?? super.standardWindowButton(type)
    }
}

@MainActor final class DragRecordingWindow: NSWindow {
    var dragEvents: [NSEvent] = []
    override var isKeyWindow: Bool { true }
    override func performDrag(with event: NSEvent) { dragEvents.append(event) }
}
