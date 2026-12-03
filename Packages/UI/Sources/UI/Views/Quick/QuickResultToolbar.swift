import AppKit
import SwiftUI

struct QuickResultToolbar: View {
    let index: Int
    let count: Int
    let zoom: Binding<CGFloat>?
    let isAudio: Bool
    let menu: WorkbenchMenuRows
    let step: (Int) -> Void
    let details: () -> Void
    let export: () -> Void
    let continueInWorkflow: () -> Void

    @State private var commandScope = WorkbenchCommandScope()
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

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
    }

    private var navigation: some View {
        let previous = isAudio ? audioText("previous") : workflowText(language, "refinement.quick.previousResult")
        let next = isAudio ? audioText("next") : workflowText(language, "refinement.quick.nextResult")
        return group("quick-artwork-navigation", label: workflowText(language, "refinement.quick.resultsAndCandidates")) {
            iconButton(previous, symbol: "chevron.left", id: "quick-artwork-previous", shortcut: "←",
                       enabled: hasPrevious) { step(-1) }
            fixedNumber("\(count == 0 ? 0 : index + 1) / \(count)", template: "\(count) / \(count)",
                        size: WorkbenchDesign.Font.body, inset: WorkbenchDesign.Space.compactInset, color: palette.foregroundColor)
            iconButton(next, symbol: "chevron.right", id: "quick-artwork-next", shortcut: "→",
                       enabled: hasNext) { step(1) }
        }
    }

    private func scaling(_ zoom: Binding<CGFloat>) -> some View {
        let percentage = Int((QuickMediaZoom.clamped(zoom.wrappedValue) * 100).rounded())
        return group("quick-artwork-zoom", label: consistencyText(language, "remaining.zoom")) {
            iconButton(workflowText(language, "refinement.quick.media.zoomOut"), symbol: "minus",
                       id: "quick-media-zoom-out", shortcut: "⌘−") { adjustZoom(zoom, by: 1 / QuickMediaZoom.step) }
            fixedNumber(WorkbenchDisplayFormat.percent(percentage, language: language),
                        template: WorkbenchDisplayFormat.percent(1200, language: language),
                        size: WorkbenchDesign.Font.caption, inset: WorkbenchDesign.Space.segmentGap, color: palette.secondaryColor)
            iconButton(workflowText(language, "refinement.quick.media.zoomIn"), symbol: "plus",
                       id: "quick-media-zoom-in", shortcut: "⌘+") { adjustZoom(zoom, by: QuickMediaZoom.step) }
            iconButton(fitLabel, symbol: "arrow.up.left.and.arrow.down.right", id: "quick-media-fit") {
                zoom.wrappedValue = QuickMediaZoom.fit
            }
        }
    }

    private var actions: some View {
        let detailsTitle = CommonText.generationDetails.text(language)
        let moreTitle = consistencyText(language, "copy.more")
        return group("quick-artwork-actions", label: CommonText.result.text(language)) {
            iconButton(detailsTitle, symbol: "info.circle", id: "quick-artwork-details", action: details)
            // The parent Export command owns Shift-Command-E.
            iconButton(CommonText.export.text(language), symbol: "square.and.arrow.up",
                       id: "quick-artwork-export", shortcut: "⇧⌘E", action: export)
            iconButton(CommonText.useResultInWorkflow.text(language), symbol: "square.stack.3d.up",
                       id: "quick-artwork-continue", action: continueInWorkflow)
            WorkbenchMenu(moreTitle, keyboardFocusable: true) {
                menu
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
        HStack(spacing: WorkbenchDesign.Space.segmentGap, content: content)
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
            .opacity(enabled ? 1 : WorkbenchDesign.Ink.mediaDisabled)
            .help(shortcut.map { "\(title) (\($0))" } ?? title)
            .accessibilityLabel(title)
            .accessibilityIdentifier(id)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: WorkbenchDesign.Icon.action, weight: .regular))
            .frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
    }

    private func audioText(_ key: String) -> String { workflowText(language, "quick.audio." + key) }

    private func adjustZoom(_ zoom: Binding<CGFloat>, by factor: CGFloat) {
        zoom.wrappedValue = QuickMediaZoom.clamped(QuickMediaZoom.clamped(zoom.wrappedValue) * factor)
    }


}

private struct QuickResultIconStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(WorkbenchButtonFeedback(shape: WorkbenchControlShape.circle, isPressed: configuration.isPressed,
                ink: preferences.resolvedAppearance.palette(for: scheme).foregroundColor,
                hoverOpacity: WorkbenchDesign.Ink.iconHover))
    }
}
