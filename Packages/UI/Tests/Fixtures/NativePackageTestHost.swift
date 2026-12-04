import AppKit
import Testing

@main struct NativePackageTestHost {
    static func main() throws {
        guard let path = ProcessInfo.processInfo.environment["D_NATIVE_PACKAGE_TEST_BUNDLE"],
              let bundle = Bundle(path: path), bundle.bundleIdentifier == "ui.UITests" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Use exactly the package's built test bundle so its test declarations and
        // production types have the same identity as the standard SwiftPM run.
        try bundle.loadAndReturnError()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            Task { await Testing.__swiftPMEntryPoint() as Never }
        }
        app.run()
        // With an actual AppKit main loop, Swift Testing terminates the process after
        // recording the run. A return here means the runner did not finish normally.
        exit(2)
    }
}
