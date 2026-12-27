import AppKit
import SwiftUI

extension View {
    package func workbenchListStyle() -> some View {
        modifier(WorkbenchListStyle())
    }

    package func workbenchListRow(selected: Bool, highlightsHover: Bool = true) -> some View {
        modifier(WorkbenchListRow(selected: selected, highlightsHover: highlightsHover))
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

private struct WorkbenchListStyle: ViewModifier {
    @State private var highlight = ListHighlight()

    func body(content: Content) -> some View {
        content
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.workbenchListHighlight, highlight)
            .onAppear { highlight.show() }
            .onDisappear { highlight.hide() }
    }
}

private struct WorkbenchListRow: ViewModifier {
    let selected: Bool
    let highlightsHover: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let opacity = selected ? WorkbenchDesign.Ink.listSelected : (highlightsHover && enabled && hovering ? WorkbenchDesign.Ink.hover : 0)
        content
            .foregroundStyle(palette.foregroundColor, palette.secondaryColor)
            .environment(\.backgroundProminence, .standard)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, WorkbenchDesign.Space.inset)
            .padding(.vertical, WorkbenchDesign.Space.compactInset)
            .background(palette.ink(opacity), in: WorkbenchControlShape.block)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onDisappear { hovering = false }
            .padding(.vertical, WorkbenchDesign.Stroke.hairline)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.ink(WorkbenchDesign.Ink.separator))
                    .frame(height: WorkbenchDesign.Stroke.hairline)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .background(ListRowMarker().allowsHitTesting(false).accessibilityHidden(true))
    }
}

private extension EnvironmentValues {
    @Entry var workbenchListHighlight: ListHighlight?
}

// AppKit reloads every row when the selection style changes. The list owns
// this override, never the rows recycled during that reload (even the last one).
@MainActor private final class ListHighlight {
    private weak var table: NSTableView?
    private var original: NSTableView.SelectionHighlightStyle?
    private var visible = false
    private var scheduled = false

    func show() {
        visible = true
        scheduleUpdate()
    }

    func hide() {
        visible = false
        restore()
    }

    func found(_ target: NSTableView) {
        if table !== target {
            restore()
            table = target
        }
        if target.selectionHighlightStyle != .none { scheduleUpdate() }
    }

    private func scheduleUpdate() {
        guard visible, !scheduled else { return }
        scheduled = true
        // Do not purge row views inside AppKit's addSubview / setWindow.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            scheduled = false
            guard visible, let table, table.window != nil,
                  table.selectionHighlightStyle != .none else { return }
            original = table.selectionHighlightStyle
            table.selectionHighlightStyle = .none
        }
    }

    private func restore() {
        let previous = original
        original = nil
        if let table, let previous, table.selectionHighlightStyle == .none {
            table.selectionHighlightStyle = previous
        }
    }
}

private struct ListRowMarker: NSViewRepresentable {
    @Environment(\.workbenchListHighlight) private var highlight

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.highlight = highlight }
    static func dismantleNSView(_ view: Marker, coordinator: Void) { view.highlight = nil }

    final class Marker: NSView {
        weak var highlight: ListHighlight? { didSet { synchronize() } }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            synchronize()
        }

        private func synchronize() {
            guard let highlight else { return }
            // Never cross a scroll boundary to reach a containing list.
            let container = sequence(first: self as NSView, next: \.superview)
                .first { $0 is NSTableView || $0 is NSScrollView }
            guard window != nil, let table = container as? NSTableView else { return }
            highlight.found(table)
        }
    }
}
