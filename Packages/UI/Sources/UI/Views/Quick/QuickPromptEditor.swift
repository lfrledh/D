import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var quickPromptHeightBudget: CGFloat = .infinity
}

/// Quick drafts keep their native editing session as the composer grows.
struct QuickPromptEditor: View {
    let value: String
    let id: String
    let label: String
    let placeholder: String?
    let maxLines: Int
    let onEdit: (String) -> Void
    let onSubmit: () -> Void
    var focusRequest: UUID? = nil
    var editorCount = 1
    @Environment(\.quickPromptHeightBudget) private var heightBudget
    @Environment(\.chatDisplayPreferences) private var preferences

    var body: some View {
        let size = CGFloat(preferences.textPointSize)
        let font = NSFont.systemFont(ofSize: size)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let minimum = max(WorkbenchDesign.Material.promptMinimumHeight, line + WorkbenchDesign.Space.contentInset)
        // Share the available height across simultaneous editors and cap only at
        // complete lines. The native view keeps its IME, selection and undo stack.
        let available = heightBudget / CGFloat(max(1, editorCount))
        let extraLines = min(CGFloat(maxLines - 1), max(0, floor((available - minimum) / line)))
        NativeTextEditor(value: value, editEpoch: 0, isEditable: true,
            accessibilityIdentifier: id, accessibilityLabel: label, onEdit: onEdit, pointSize: size,
            sendsOnReturn: preferences.sendShortcut == .return, alwaysSubmitCommandReturn: true,
            onSubmit: onSubmit, contentHeight: minimum...(minimum + extraLines * line),
            placeholder: placeholder, focusRequest: focusRequest)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
