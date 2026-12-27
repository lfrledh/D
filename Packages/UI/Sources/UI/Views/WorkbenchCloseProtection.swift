import DWorkbench
import SwiftUI

extension View {
    /// Map service errors before crossing into the presentation-only module.
    func workbenchCloseProtection(isDirty: Bool, isSaving: Bool = false, allowsDiscard: Bool = true,
                                  save: (() async throws -> Void)? = nil) -> some View {
        let protected: (() async throws -> Void)? = save.map { action in
            return {
                do { try await action() }
                catch {
                    throw WorkbenchPanelSaveFailure(issue: DIssue(presenting: error, fallbackCode: "workflow.status.pendingSave"),
                                                    diagnostic: error.localizedDescription)
                }
            }
        }
        return workbenchPanelProtection(isDirty: isDirty, isSaving: isSaving, allowsDiscard: allowsDiscard, save: protected)
    }
}
