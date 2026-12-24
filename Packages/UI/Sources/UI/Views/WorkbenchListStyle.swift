import AppKit
import SwiftUI

extension View {
    func workbenchListStyle() -> some View {
        modifier(WorkbenchListStyle())
    }

    func workbenchListRow(selected: Bool) -> some View {
        modifier(WorkbenchListRow(selected: selected))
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
    }
}

private struct WorkbenchListRow: ViewModifier {
    let selected: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let opacity = selected ? WorkbenchDesign.Ink.listSelected : (enabled && hovering ? WorkbenchDesign.Ink.hover : 0)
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

// All visible rows share one saved style. Recycling a single row must not
// restore the blue highlight while other rows are still on screen.
@MainActor private final class ListHighlight {
    private weak var table: NSTableView?
    private var original: NSTableView.SelectionHighlightStyle = .regular
    private var rows = Set<ObjectIdentifier>()

    func attach(_ row: NSView, to target: NSTableView) {
        if table !== target {
            restore()
            table = target
            original = target.selectionHighlightStyle
        }
        rows.insert(ObjectIdentifier(row))
        if target.selectionHighlightStyle != .none {
            target.selectionHighlightStyle = .none
        }
    }

    func detach(_ row: NSView) {
        rows.remove(ObjectIdentifier(row))
        if rows.isEmpty { restore() }
    }

    private func restore() {
        if let table, table.selectionHighlightStyle == .none {
            table.selectionHighlightStyle = original
        }
        table = nil
        rows.removeAll()
    }
}

private struct ListRowMarker: NSViewRepresentable {
    @Environment(\.workbenchListHighlight) private var highlight

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.highlight = highlight }
    static func dismantleNSView(_ view: Marker, coordinator: Void) { view.highlight = nil }

    final class Marker: NSView {
        var highlight: ListHighlight? {
            didSet {
                if oldValue !== highlight { oldValue?.detach(self) }
                synchronize()
            }
        }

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
            guard window != nil, let table = container as? NSTableView else {
                highlight.detach(self)
                return
            }
            highlight.attach(self, to: table)
        }
    }
}
