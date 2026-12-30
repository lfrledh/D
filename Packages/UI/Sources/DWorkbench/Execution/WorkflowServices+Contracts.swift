import Darwin
import Foundation

extension WorkflowServices: WorkflowDeclaredExecuting {}
extension WorkflowServices: WorkflowMediaPublishing {}

extension WorkflowServices {
    // Creating a child needs both write and search permission on the directory.
    // This is a preflight only. The store still checks the opened directory identity.
    nonisolated static func canPublishExport(to directory: URL) -> Bool {
        FileManager.default.isWritableFile(atPath: directory.path) && Darwin.access(directory.path, X_OK) == 0
    }
}
