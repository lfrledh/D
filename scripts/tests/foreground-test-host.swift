// Runs the built UI test bundle (TEST_BUNDLE) inside a real foreground application.
//   host --xctest <Class>        one XCTest class
//   host --no-parallel [...]     Swift Testing, with its usual options
// Key windows, focus and lazy rows need an active app, which `swift test` never is. Its
// runner has also ended the window tests early without a closing record.
import AppKit
import Testing
import XCTest

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: .init(x: 50, y: 20, width: 160, height: 40), styleMask: .titled, backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
window.title = "D · Tests"
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
try Bundle(path: ProcessInfo.processInfo.environment["TEST_BUNDLE"]!)!.loadAndReturnError()
// A run-loop timer keeps nested run loops able to drain the main queue.
Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { _ in
    guard app.isActive else {
        print("Foreground host could not become active; nothing was run.")
        exit(3)
    }
    if CommandLine.arguments[1] == "--xctest" {
        let suite = XCTestSuite(forTestCaseClass: NSClassFromString("UITests." + CommandLine.arguments[2])!)
        suite.run()
        exit(suite.testRun!.executionCount > 0 && suite.testRun!.hasSucceeded ? 0 : 1)
    }
    Task { @MainActor in exit(await Testing.__swiftPMEntryPoint()) }
}
app.run()
