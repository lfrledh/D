import AppKit
import DInference
import Observation
import DWorkbench
import SwiftUI

/// Keep the original editor, including its raw numeric binding, field focus
/// request and model-specific choice restrictions, in the chat settings row.
extension QuickParameterField {
    func chatSettingsRow() -> some View {
        var input = self
        input.hidesTitle = true
        return ChatModelParameterRow(input: input)
    }
}

private struct ChatModelParameterRow: View {
    let input: QuickParameterField
    @Environment(\.dLanguageStore) private var language

    private var numeric: Bool {
        switch input.field.kind {
        case .integer, .decimal: true
        default: false
        }
    }

    var body: some View {
        let title = input.titleOverride ?? WorkflowCanvasPresentation.fieldTitle(
            operationID: input.operationID, field: input.field, language: language)
        ChatSettingRow(title: title, numeric: numeric) {
            let editor = input.toggleStyle(.switch).accessibilityLabel(title)
            if case .choice = input.field.kind, let value = input.value.string {
                editor.help(WorkflowCanvasPresentation.choiceTitle(operationID: input.operationID, fieldID: input.field.id, value: value, language: language))
            } else {
                editor
            }
        }
    }
}
