import AppKit
import SwiftUI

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
    @Environment(\.chatDisplayPreferences) private var preferences

    var body: some View {
        let size = CGFloat(preferences.textPointSize)
        let font = NSFont.systemFont(ofSize: size)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let minimum = max(WorkbenchDesign.Material.promptMinimumHeight, line + WorkbenchDesign.Space.contentInset)
        NativeTextEditor(value: value, editEpoch: 0, isEditable: true,
            accessibilityIdentifier: id, accessibilityLabel: label, onEdit: onEdit, pointSize: size,
            sendsOnReturn: preferences.sendShortcut == .return, alwaysSubmitCommandReturn: true, onSubmit: onSubmit, contentHeight: minimum...(minimum + CGFloat(maxLines - 1) * line),
            placeholder: placeholder, focusRequest: focusRequest)
            .fixedSize(horizontal: false, vertical: true)
    }
}
