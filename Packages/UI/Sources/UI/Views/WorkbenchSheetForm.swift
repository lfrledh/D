import SwiftUI

private struct WorkbenchSheetFont: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    @Environment(\.chatDisplayPreferences) private var preferences

    func body(content: Content) -> some View {
        content.font(.system(size: size * CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body,
                             weight: weight))
    }
}

extension View {
    func workbenchSheetFont(_ size: CGFloat, weight: Font.Weight = .regular) -> some View {
        modifier(WorkbenchSheetFont(size: size, weight: weight))
    }
}

/// Lay out the existing settings sections and controls without introducing a second form model.
struct WorkbenchSheetForm<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                ForEach(sections: content) { section in
                    if !section.header.isEmpty {
                        ForEach(section.header) { header in
                            header.workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                                .padding(.horizontal, WorkbenchDesign.Sheet.headingInset).padding(.top, WorkbenchDesign.Sheet.sectionTopInset)
                        }
                    }
                    if !section.content.isEmpty {
                        WorkbenchSheetRows {
                            ForEach(section.content) { $0 }
                        }
                    }
                    ForEach(section.footer) { footer in
                        footer.workbenchSheetFont(WorkbenchDesign.Font.caption)
                            .foregroundStyle(palette.secondaryColor).padding(.horizontal, WorkbenchDesign.Sheet.headingInset)
                    }
                }
            }
        }
        .toggleStyle(.switch)
    }
}

/// A group keeps its existing row order, actions and identifiers in each sheet.
struct WorkbenchSheetRows<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        Group(subviews: content) { rows in
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id {
                        Rectangle().fill(palette.ink(WorkbenchDesign.Ink.separator)).frame(height: WorkbenchDesign.Stroke.hairline)
                            .accessibilityHidden(true)
                    }
                    row.frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.sheetRow, alignment: .leading)
                }
            }
        }
        .padding(.leading, WorkbenchDesign.Sheet.blockLeading).padding(.trailing, WorkbenchDesign.Sheet.blockTrailing)
        .background(palette.ink(WorkbenchDesign.Ink.block),
                    in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock, style: .continuous))
    }
}

struct WorkbenchSheetGroupStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            configuration.label.workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                .padding(.horizontal, WorkbenchDesign.Sheet.headingInset)
            WorkbenchSheetRows { configuration.content }
        }
        .padding(.top, WorkbenchDesign.Sheet.sectionTopInset)
    }
}
