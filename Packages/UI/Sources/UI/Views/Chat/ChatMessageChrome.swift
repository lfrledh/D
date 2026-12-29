import AppKit
import SwiftUI

/// Match the native text container, including the first and last line insets.
@MainActor func chatEditorLineHeight(lines: Int, font: NSFont) -> CGFloat {
    NativeTextEditor.fittedHeight(text: String(repeating: "M\n", count: lines - 1) + "M",
        font: font, width: WorkbenchDesign.Shell.minimumCenterWidth, range: 0...CGFloat.greatestFiniteMagnitude)
}

@MainActor func chatEditorHeightRange(pointSize: CGFloat) -> ClosedRange<CGFloat> {
    let font = NSFont.systemFont(ofSize: pointSize)
    let minimum = chatEditorLineHeight(lines: WorkbenchDesign.Chat.minimumRulesLines, font: font)
    let maximum = chatEditorLineHeight(lines: WorkbenchDesign.Chat.maximumRulesLines, font: font)
    return minimum...maximum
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

/// The existing format editor still owns the draft, validation and Apply action.
struct ChatFormatPopover<Editor: View>: View {
    let title: String
    let value: String

    @ViewBuilder let editor: () -> Editor
    @State private var isPresented = false

    var body: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            Text(title)
            Spacer(minLength: 0)
            Button { isPresented.toggle() } label: {
                ChatSettingsMenuLabel(title: value)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
            .help(title + " · " + value).accessibilityLabel(title).accessibilityValue(value)
            .workbenchPopover(isPresented: $isPresented, title: title) {
                WorkbenchScrollView {
                    editor()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(WorkbenchDesign.Space.contentInset)
                }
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
            Text(title).lineLimit(1).help(title)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: WorkbenchDesign.Icon.chevron))
                .accessibilityHidden(true)
        }
        .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.trailing, WorkbenchDesign.Space.block)
        .frame(minHeight: WorkbenchDesign.Height.control)
    }
}

struct ChatRowButtonStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(WorkbenchButtonFeedback(
            shape: WorkbenchControlShape.block,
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
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(WorkbenchButtonFeedback(shape: WorkbenchControlShape.circle, isPressed: configuration.isPressed,
                hoverOpacity: WorkbenchDesign.Ink.iconHover, pressedOpacity: 0.12))
            .opacity(enabled ? 1 : 0.4)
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
