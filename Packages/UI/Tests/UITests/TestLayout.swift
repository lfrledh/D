import AppKit
import DTestSupport

/// Compare the mounted hierarchy across main-loop passes, not only the outer frame.
/// No image hashes: cursor blinks, video and system materials may keep changing.
/// For asynchronous data (loading, focus, navigation), also pass a readiness check.
private struct MountedGeometry: Equatable {
    let id: ObjectIdentifier
    let frame: CGRect
    let bounds: CGRect
    let hidden: Bool
    let alpha: CGFloat

    @MainActor static func collect(_ view: NSView, into result: inout [Self]) {
        result.append(.init(id: ObjectIdentifier(view), frame: view.frame, bounds: view.bounds,
                            hidden: view.isHidden, alpha: view.alphaValue))
        for child in view.subviews { collect(child, into: &result) }
    }
}

extension NSView {
    @MainActor
    func waitForTestLayout(file: StaticString = #fileID, line: UInt = #line,
                           matching ready: () throws -> Bool = { true }) async throws {
        var previous: [MountedGeometry]?
        var stable = 0
        try await waitForTestState(.seconds(2), poll: .milliseconds(12), file: file, line: line) {
            self.layoutSubtreeIfNeeded()
            guard try ready(), !self.needsLayout else {
                previous = nil
                stable = 0
                return false
            }
            var current: [MountedGeometry] = []
            MountedGeometry.collect(self, into: &current)
            stable = previous == current ? stable + 1 : 0
            previous = current
            return stable >= 2
        }
    }
}
