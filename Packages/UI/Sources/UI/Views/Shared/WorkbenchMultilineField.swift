import AppKit
import SwiftUI

/// Give form editors the same top inset, IME, scrolling and undo behavior as the composer.
struct WorkbenchMultilineField: View {
    @Binding var text: String
    let identifier: String
    let label: String
    var lines: ClosedRange<Int>? = nil
    var placeholder: String? = nil
    var monospaced = false
    var focusRequest: UUID? = nil
    @Environment(\.isEnabled) private var isEnabled

    private var height: ClosedRange<CGFloat>? {
        guard let lines else { return nil }
        let font = NSFont.preferredFont(forTextStyle: .body)
        let line = ceil(font.ascender - font.descender + font.leading)
        return (CGFloat(lines.lowerBound) * line + 12)...(CGFloat(lines.upperBound) * line + 12)
    }

    var body: some View {
        NativeTextEditor(value: text, editEpoch: 0, isEditable: isEnabled,
            accessibilityIdentifier: identifier, accessibilityLabel: label,
            onEdit: { text = $0 }, contentHeight: height, placeholder: placeholder,
            focusRequest: focusRequest, liveValue: $text, monospaced: monospaced)
    }
}
