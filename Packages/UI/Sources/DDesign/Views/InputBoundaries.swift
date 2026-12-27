import AppKit
import UniformTypeIdentifiers

extension UTType {
    package static let workflowCanvasItem = UTType(
        exportedAs: "org.d-workbench.canvas-item",
        conformingTo: .data
    )
}

package enum WorkbenchPasteboard {
    package static func isInternal(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains(NSPasteboard.PasteboardType(UTType.workflowCanvasItem.identifier)) == true
    }
}

/// A drag or connection target that owns pointer events independently of scrolling.
package protocol WorkbenchScrollEventBoundary: AnyObject {}
