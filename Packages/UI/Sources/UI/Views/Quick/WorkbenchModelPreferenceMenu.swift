import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

/// Both menus act on the displayed choice. A blocked or masked preference
/// remains independently removable without changing the current node or draft.
@MainActor @WorkbenchMenuBuilder
func workflowModelPreferenceRows(owner: ProjectSession, operation: String, quick: Bool,
                                 selection: WorkflowModelResolution?, language: UILanguageStore?,
                                 isCurrent: @escaping @MainActor () -> Bool,
                                 report: @escaping @MainActor (DIssue) -> Void) -> WorkbenchMenuRows {
    if let store = owner.currentStore, owner.modelLibrary != nil, !owner.isTemporaryChatWorkspace,
       let definition = WorkflowRegistry.standard.operation(operation)?.definition, definition.modelKind != nil {
        let saved = owner.workflowModelPreference(operation: operation, quick: quick)
        let current = {
            owner.currentStore === store && !owner.isChangingProject && !owner.isBusy && isCurrent() &&
                owner.workflowModelPreference(operation: operation, quick: quick) == saved
        }
        let update: (String?) -> Void = { identity in
            Task { @MainActor in
                let changed = await owner.preferWorkflowModel(identity, operation: operation, quick: quick) {
                    guard current() else { return false }
                    guard let identity else { return true }
                    let manual = selection?.source == .manual ? identity : nil
                    return owner.workflowSelection(operation: operation, manual: manual) == selection
                }
                if !changed, current() {
                    let code = "workflow.model.preferenceFailed"
                    report(.init(workflowText(language, code), code: code))
                }
            }
        }
        WorkbenchMenuDivider()
        let selected = saved != nil && selection?.identity == saved
        WorkbenchMenuAction(workflowText(language, quick ? "workflow.model.preferQuick" : "workflow.model.preferProject"),
                            checked: selected) {
            if let identity = selection?.identity { update(identity) }
        }.disabled(selected || selection?.identity == nil || selection?.blocker != nil || !current()).validation(current)
        if let saved {
            let name = WorkbenchModelCard.selectedName(definition: definition, modelID: saved,
                choices: owner.explicitModelChoices, language: language) ?? saved
            WorkbenchMenuAction(workflowText(language, quick ? "workflow.model.clearQuick" : "workflow.model.clearProject",
                                             arguments: ["model": name])) {
                update(nil)
            }.disabled(!current()).validation(current)
        }
    }
}
