import SwiftUI

package struct WorkbenchDivider: View {
    package var axis: Axis = .horizontal
    @Environment(\.chatDisplayPreferences) private var display
    @Environment(\.colorScheme) private var scheme

    package var body: some View {
        let vertical = axis == .vertical
        Rectangle().fill(display.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.separator))
            .frame(width: vertical ? WorkbenchDesign.Stroke.hairline : nil,
                   height: vertical ? nil : WorkbenchDesign.Stroke.hairline)
            .padding(vertical ? .vertical : .horizontal, 14)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
    package init(axis: Axis = .horizontal) {
        self.axis = axis
    }
}

package struct WorkbenchActionRow: View {
    package let title: String
    package let icon: String
    package let value: String?
    @Environment(\.workbenchGroupedRow) private var grouped
    package let opens: Bool
    package let action: () -> Void
    @Environment(\.chatDisplayPreferences) private var display
    @Environment(\.colorScheme) private var scheme

    package init(_ title: String, icon: String, value: String? = nil, opens: Bool = true, action: @escaping () -> Void) {
        self.title = title; self.icon = icon; self.value = value
        self.opens = opens; self.action = action
    }
    package var body: some View {
        let size = CGFloat(display.textPointSize)
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: max(16, size)).accessibilityHidden(true)
                Text(title).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let value { Text(value).foregroundStyle(.workbenchDetail).lineLimit(1).help(value) }
                if opens { Image(systemName: "chevron.right").workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).accessibilityHidden(true) }
            }
            .font(.system(size: size))
            .padding(.horizontal, grouped ? 0 : 10).padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: max(40, size + 16), alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchRowButtonStyle())
        .help(title)
    }
}

/// A real toggle remains the accessibility and keyboard owner.
package struct WorkbenchCheckboxStyle: ToggleStyle {
    @Environment(\.chatDisplayPreferences) private var display
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    package func makeBody(configuration: Configuration) -> some View {
        let palette = display.resolvedAppearance.palette(for: scheme)
        let side = max(15, CGFloat(display.textPointSize))
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 7) {
                let box = RoundedRectangle(cornerRadius: side / 4, style: .continuous)
                ZStack {
                    if configuration.isOn || configuration.isMixed {
                        box.fill(palette.accentColor)
                        Image(systemName: configuration.isMixed ? "minus" : "checkmark")
                            .font(.system(size: side * 0.72, weight: .bold)).foregroundStyle(.white)
                    } else {
                        box.strokeBorder(palette.ink(0.58), lineWidth: 1)
                    }
                }
                .frame(width: side, height: side).accessibilityHidden(true)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .opacity(enabled ? 1 : 0.55)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.checkbox)
        }
    }
    package init() {}
}
