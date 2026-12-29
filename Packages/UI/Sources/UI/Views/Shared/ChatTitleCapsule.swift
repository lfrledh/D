import AppKit
import SwiftUI

/// Shared by the conversation and single-generation titles. The caller owns the actions.
struct ChatTitleCapsule<Status: View, Actions: View>: View {
    let title: String
    @ViewBuilder let status: () -> Status
    @ViewBuilder let actions: () -> Actions
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let scale = CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body
        HStack(spacing: WorkbenchDesign.Space.labelInset) {
            Text(title).font(.system(size: WorkbenchDesign.Font.body * scale, weight: .semibold))
                .lineLimit(1).help(title)
            status().font(.system(size: WorkbenchDesign.Font.caption * scale)).foregroundStyle(palette.secondaryColor)
                .lineLimit(1)
            HStack(spacing: WorkbenchDesign.Space.segmentGap, content: actions).fixedSize()
        }
        .foregroundStyle(palette.foregroundColor)
        .padding(.leading, WorkbenchDesign.Space.groupInset).padding(.trailing, WorkbenchDesign.Space.compactInset)
        .frame(minHeight: WorkbenchDesign.Height.bar)
        .workbenchPanel(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("glass-chat-title")
        .workbenchMeasureLayout("glass-chat-title")
        .padding(.horizontal, WorkbenchDesign.Space.composerSide)
        .frame(maxWidth: .infinity)
    }
}

struct ChatChromeIconStyle: ButtonStyle {
    let diameter: CGFloat
    var fill: Double = 0
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let ink = preferences.resolvedAppearance.palette(for: scheme).foregroundColor
        let shape = WorkbenchControlShape.circle
        configuration.label.frame(minWidth: diameter, minHeight: diameter)
            .foregroundStyle(ink)
            .background(ink.opacity(fill), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed,
                ink: ink, hoverOpacity: WorkbenchDesign.Ink.iconHover))
            .opacity(isEnabled ? 1 : WorkbenchDesign.Ink.disabled)
    }
}
