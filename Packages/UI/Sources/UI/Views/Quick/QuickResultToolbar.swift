import AppKit
import SwiftUI

struct QuickResultToolbar: View {
    let index: Int
    let count: Int
    let zoom: Binding<CGFloat>?
    let isAudio: Bool
    let canSaveAudio: Bool
    let canRetry: Bool
    let step: (Int) -> Void
    let details: () -> Void
    let export: () -> Void
    let continueInWorkflow: () -> Void
    let saveAudio: () -> Void
    let retry: () -> Void

    @State private var commandScope = WorkbenchCommandScope()
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.workbenchContentVisible) private var visible

    private var mediaZoom: Binding<CGFloat>? { isAudio ? nil : zoom }
    private var hasPrevious: Bool { count > 0 && index > 0 }
    private var hasNext: Bool { count > 0 && index < count - 1 }
    private var fitLabel: String { workflowText(language, "refinement.quick.media.fit") }
    private var typeScale: CGFloat { CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body }
    private var palette: WorkbenchPalette { preferences.resolvedAppearance.palette(for: scheme) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: WorkbenchDesign.Space.gap) {
                navigation
                if let mediaZoom { scaling(mediaZoom) }
                actions
            }
            .fixedSize()

            if let mediaZoom {
                VStack(spacing: WorkbenchDesign.Space.gap) {
                    HStack(spacing: WorkbenchDesign.Space.gap) {
                        navigation
                        scaling(mediaZoom)
                    }
                    actions
                }
                .fixedSize()
            }
        }
        .environment(\.workbenchSurfaceGroup, "quick-artwork:\(ObjectIdentifier(commandScope))")
        .frame(maxWidth: .infinity)
        .background(WorkbenchCommandWindow(scope: commandScope))
        .focusable()
        .onKeyPress(phases: .down) { handleKey($0) }
    }

    private var navigation: some View {
        let previous = isAudio ? audioText("previous") : workflowText(language, "refinement.quick.previousResult")
        let next = isAudio ? audioText("next") : workflowText(language, "refinement.quick.nextResult")
        return group("quick-artwork-navigation", label: workflowText(language, "refinement.quick.resultsAndCandidates")) {
            iconButton(previous, symbol: "chevron.left", id: "quick-artwork-previous", shortcut: "←",
                       enabled: hasPrevious) { step(-1) }
            fixedNumber("\(count == 0 ? 0 : index + 1) / \(count)", template: "\(count) / \(count)",
                        size: WorkbenchDesign.Font.body, inset: 4, color: palette.foregroundColor)
            iconButton(next, symbol: "chevron.right", id: "quick-artwork-next", shortcut: "→",
                       enabled: hasNext) { step(1) }
        }
    }

    private func scaling(_ zoom: Binding<CGFloat>) -> some View {
        let percentage = Int((QuickMediaZoom.clamped(zoom.wrappedValue) * 100).rounded())
        return group("quick-artwork-zoom", label: consistencyText(language, "remaining.zoom")) {
            iconButton(workflowText(language, "refinement.quick.media.zoomOut"), symbol: "minus",
                       id: "quick-media-zoom-out", shortcut: "⌘−") { adjustZoom(zoom, by: 1 / QuickMediaZoom.step) }
            fixedNumber("\(percentage)%", template: "1200%",
                        size: WorkbenchDesign.Font.caption, inset: 2, color: palette.secondaryColor)
            iconButton(workflowText(language, "refinement.quick.media.zoomIn"), symbol: "plus",
                       id: "quick-media-zoom-in", shortcut: "⌘+") { adjustZoom(zoom, by: QuickMediaZoom.step) }
            iconButton(fitLabel, symbol: "arrow.up.left.and.arrow.down.right", id: "quick-media-fit") {
                zoom.wrappedValue = QuickMediaZoom.fit
            }
        }
    }

    private var actions: some View {
        let detailsTitle = isAudio ? audioText("details") : workflowText(language, "refinement.quick.resultDetails")
        let moreTitle = consistencyText(language, "copy.more")
        return group("quick-artwork-actions", label: workflowText(language, "workflow.kind.result")) {
            iconButton(detailsTitle, symbol: "info.circle", id: "quick-artwork-details", action: details)
            // The parent Export command owns Shift-Command-E.
            iconButton(baselineText(language, "label.exportAction"), symbol: "square.and.arrow.up",
                       id: "quick-artwork-export", shortcut: "⇧⌘E", action: export)
            iconButton(baselineText(language, "label.useResultInWorkflow"), symbol: "square.stack.3d.up",
                       id: "quick-artwork-continue", action: continueInWorkflow)
            WorkbenchMenu(moreTitle, keyboardFocusable: true) {
                if isAudio {
                    WorkbenchMenuAction(audioText("save"), systemImage: "square.and.arrow.down", action: saveAudio)
                        .disabled(!canSaveAudio)
                    WorkbenchMenuAction(audioText("export"), systemImage: "square.and.arrow.up", action: export)
                    WorkbenchMenuAction(audioText("continue"), action: continueInWorkflow)
                    WorkbenchMenuDivider()
                }
                WorkbenchMenuAction(baselineText(language, "retry.generate"), action: retry)
                    .disabled(!canRetry)
            } label: {
                icon("ellipsis")
            }
            .buttonStyle(QuickResultIconStyle())
            .help(moreTitle)
            .accessibilityLabel(moreTitle)
            .accessibilityIdentifier("quick-artwork-more")
        }
    }

    private func group<Content: View>(_ id: String, label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 2, content: content)
            .padding(WorkbenchDesign.Space.cornerInset)
            .frame(height: WorkbenchDesign.Height.bar)
            .fixedSize()
            .workbenchPanel(in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
            .modifier(WorkbenchMeasuredID(id: id))
    }

    private func fixedNumber(_ value: String, template: String, size: CGFloat, inset: CGFloat, color: Color) -> some View {
        Text(verbatim: template)
            .hidden()
            .overlay { Text(verbatim: value).fixedSize() }
            .font(.system(size: size * typeScale).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, inset)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(value)
    }

    private func iconButton(_ title: String, symbol: String, id: String, shortcut: String? = nil,
                            enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol) }
            .buttonStyle(QuickResultIconStyle())
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.40)
            .help(shortcut.map { "\(title) (\($0))" } ?? title)
            .accessibilityLabel(title)
            .accessibilityIdentifier(id)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .regular))
            .frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
            .contentShape(.interaction, Circle())
    }

    private func audioText(_ key: String) -> String { workflowText(language, "quick.audio." + key) }

    private func adjustZoom(_ zoom: Binding<CGFloat>, by factor: CGFloat) {
        zoom.wrappedValue = QuickMediaZoom.clamped(QuickMediaZoom.clamped(zoom.wrappedValue) * factor)
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard visible, commandScope.permitsVisibleCommands, NSApp.modalWindow == nil,
              !(commandScope.window?.firstResponder is NSTextView) else { return .ignored }
        let modifiers = press.modifiers.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty {
            if press.key == .leftArrow, hasPrevious { step(-1); return .handled }
            if press.key == .rightArrow, hasNext { step(1); return .handled }
            return .ignored
        }
        guard let mediaZoom, modifiers.subtracting(.shift) == .command else { return .ignored }
        if press.key == "-", modifiers == .command {
            adjustZoom(mediaZoom, by: 1 / QuickMediaZoom.step)
            return .handled
        }
        if press.key == "+" || press.key == "=" {
            adjustZoom(mediaZoom, by: QuickMediaZoom.step)
            return .handled
        }
        return .ignored
    }
}

private struct QuickResultIconStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(WorkbenchButtonFeedback(shape: Circle(), isPressed: configuration.isPressed,
                ink: preferences.resolvedAppearance.palette(for: scheme).foregroundColor,
                hoverOpacity: WorkbenchDesign.Ink.iconHover))
    }
}
