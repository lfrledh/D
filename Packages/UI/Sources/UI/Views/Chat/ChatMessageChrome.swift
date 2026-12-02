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
        .frame(height: WorkbenchDesign.Height.bar)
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
        configuration.label.frame(width: diameter, height: diameter)
            .foregroundStyle(ink)
            .background(ink.opacity(fill), in: Circle())
            .modifier(WorkbenchButtonFeedback(shape: Circle(), isPressed: configuration.isPressed,
                ink: ink, hoverOpacity: WorkbenchDesign.Ink.iconHover))
            .opacity(isEnabled ? 1 : WorkbenchDesign.Ink.disabled)
    }
}

struct ChatContentBlock: ViewModifier {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading)
            .background(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.block),
                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
    }
}

struct ChatSettingsDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.dLanguageStore) private var language
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    configuration.label
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: WorkbenchDesign.Icon.small))
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: WorkbenchDesign.Height.row)
                .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
                .contentShape(Rectangle())
            }.buttonStyle(ChatRowButtonStyle())
                .accessibilityValue(workflowText(language, configuration.isExpanded
                    ? "metadata.panel.workspace.treeExpanded" : "metadata.panel.workspace.treeCollapsed"))
            if configuration.isExpanded {
                configuration.content.disclosureGroupStyle(.automatic)
                    .padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.bottom, WorkbenchDesign.Space.block)
            }
        }
    }
}

/// The existing format editor still owns the draft, validation and Apply action.
struct ChatFormatPopoverStyle: DisclosureGroupStyle {
    let title: String
    let value: String

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            configuration.label
            Spacer(minLength: 0)
            Button { configuration.isExpanded.toggle() } label: {
                ChatSettingsMenuLabel(title: value)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shapeIsCircle: false))
            .help(title).accessibilityLabel(title).accessibilityValue(value)
            .popover(isPresented: configuration.$isExpanded, arrowEdge: .trailing) {
                WorkbenchScrollView {
                    configuration.content.disclosureGroupStyle(.automatic).padding(WorkbenchDesign.Space.contentInset)
                }.frame(width: 300, height: 360)
            }
        }
        .frame(minHeight: WorkbenchDesign.Height.row)
        .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
    }
}

struct ChatSettingsMenuLabel: View {
    let title: String
    var body: some View {
        HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Text(title).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: WorkbenchDesign.Icon.chevron))
                .accessibilityHidden(true)
        }
        .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.trailing, WorkbenchDesign.Space.block)
        .frame(height: WorkbenchDesign.Height.control)
        .contentShape(Capsule())
    }
}

struct ChatRowButtonStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(WorkbenchButtonFeedback(
            shape: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous),
            isPressed: configuration.isPressed, ink: preferences.resolvedAppearance.palette(for: scheme).foregroundColor))
    }
}

struct ChatMenuScope: ViewModifier {
    let contextID: String
    @Environment(\.workbenchMenuContext) private var inherited

    func body(content: Content) -> some View {
        content.environment(\.workbenchMenuContext, inherited + ":" + contextID)
    }
}

struct ChatMessageIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ChatMessageIconBody(configuration: configuration)
    }
    private struct ChatMessageIconBody: View {
        let configuration: Configuration
        @State private var hovered = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label.contentShape(Circle())
                .background(.primary.opacity(configuration.isPressed ? 0.12 : (hovered || focused) && enabled ? WorkbenchDesign.Ink.iconHover : 0), in: Circle())
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovered = $0 }
        }
    }
}

struct ChatMessageChrome<Content: View, Actions: View, Footer: View>: View {
    let user: Bool
    let latestAnswer: Bool
    @ViewBuilder let content: (Binding<Bool>) -> Content
    @ViewBuilder let actions: (Binding<Bool>, Binding<Bool>) -> Actions
    @ViewBuilder let footer: () -> Footer
    @State private var actionFocused = false
    @State private var menuOpen = false
    var body: some View {
        ChatMessageStack(user: user) {
            content($menuOpen)
            actions($actionFocused, $menuOpen)
            VStack(alignment: user ? .trailing : .leading, spacing: 0) { footer() }
        }
        .contentShape(Rectangle())
    }
}
