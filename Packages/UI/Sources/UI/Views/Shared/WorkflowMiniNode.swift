import DDesign
import SwiftUI

struct WorkflowMiniNodeLabel: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let factor = CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 16)).frame(width: 16)
                Text(title).font(.system(size: WorkbenchDesign.Font.body * factor, weight: .semibold)).lineLimit(1)
            }
            Text(detail).font(.system(size: WorkbenchDesign.Font.caption * factor)).foregroundStyle(palette.ink(0.55)).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

struct WorkflowMiniNodeAppearance: ViewModifier {
    let selected: Bool
    let focused: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.workbenchKeyboardFocusVisible) private var focusVisible
    @Environment(\.workbenchHoverEnabled) private var hoverEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @GestureState private var pressing = false
    func body(content: Content) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let shape = WorkbenchControlShape.rounded(12)
        content.padding(.horizontal, 10).frame(minHeight: 52)
            .background(palette.ink(hoverEnabled && hovering ? WorkbenchDesign.Ink.hover : selected ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block), in: shape)
            .overlay { shape.strokeBorder(focused && focusVisible ? palette.accentColor : palette.ink(WorkbenchDesign.Ink.divider), lineWidth: 1).allowsHitTesting(false) }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .simultaneousGesture(DragGesture(minimumDistance: 0).updating($pressing) { _, active, _ in active = true })
            .scaleEffect(pressing && !reduceMotion && !preferences.resolvedAppearance.lightweight && preferences.resolvedAppearance.motion > 0 ? 0.98 : 1)
    }
}
