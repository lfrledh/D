import SwiftUI

extension EnvironmentValues {
    @Entry var workbenchGroupedRow = false
    @Entry var workbenchSheetTextInset: CGFloat = WorkbenchDesign.Sheet.blockLeading
}

private struct WorkbenchSheetTextPadding: ViewModifier {
    @Environment(\.workbenchSheetTextInset) private var inset
    @Environment(\.workbenchGroupedRow) private var grouped

    func body(content: Content) -> some View {
        content.padding(.horizontal, grouped ? 0 : inset)
    }
}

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
    /// Headings and notes outside cards share the panel title's leading edge.
    func workbenchSheetTextPadding() -> some View { modifier(WorkbenchSheetTextPadding()) }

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
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                ForEach(sections: content) { section in
                    if !section.header.isEmpty {
                        ForEach(section.header) { header in
                            header.workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                                .workbenchSheetTextPadding().padding(.top, WorkbenchDesign.Sheet.sectionTopInset)
                        }
                    }
                    if !section.content.isEmpty {
                        WorkbenchSheetRows {
                            ForEach(section.content) { $0 }
                        }
                    }
                    ForEach(section.footer) { footer in
                        footer.workbenchSheetFont(WorkbenchDesign.Font.caption)
                            .foregroundStyle(palette.secondaryColor).workbenchSheetTextPadding()
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .tint(palette.accentColor)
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
                        WorkbenchDivider()
                    }
                    row.padding(.vertical, WorkbenchDesign.Space.compactInset)
                        .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
                        .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.sheetRow, alignment: .leading)
                }
            }
        }
        .environment(\.workbenchGroupedRow, true)
        .padding(.vertical, WorkbenchDesign.Space.block)
        .background(palette.ink(WorkbenchDesign.Ink.block),
                    in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock, style: .continuous))
    }
}

struct WorkbenchSheetGroupStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            configuration.label.workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                .workbenchSheetTextPadding()
            WorkbenchSheetRows { configuration.content }
        }
        .padding(.top, WorkbenchDesign.Sheet.sectionTopInset)
    }
}

private struct WorkbenchSettingNote: ViewModifier {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.workbenchSheetFont(WorkbenchDesign.Font.caption)
            .foregroundStyle(preferences.resolvedAppearance.palette(for: scheme).secondaryColor)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    func workbenchSettingNote() -> some View { modifier(WorkbenchSettingNote()) }
}

/// A note belongs to its label, so the enclosing card only separates controls.
struct WorkbenchSettingRow<Control: View>: View {
    let title: String
    let note: String?
    let noteIdentifier: String?
    let control: Control

    init(_ title: String, note: String? = nil, noteIdentifier: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.note = note
        self.noteIdentifier = noteIdentifier
        self.control = control()
    }

    var body: some View {
        HStack(spacing: WorkbenchDesign.Space.contentInset) {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                Text(verbatim: title).fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(verbatim: note).workbenchSettingNote().modifier(WorkbenchMeasuredID(id: noteIdentifier))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep the workbench popup's checks, keyboard handling and context validation.
struct WorkbenchSettingPicker<Value: Hashable>: View {
    let title: String
    let selection: Binding<Value>
    let choices: WorkbenchChoiceRows<Value>
    let display: String?

    init(_ title: String, selection: Binding<Value>, display: String? = nil,
         @WorkbenchChoiceBuilder<Value> content: () -> WorkbenchChoiceRows<Value>) {
        self.title = title
        self.selection = selection
        self.choices = content()
        self.display = display
    }

    var body: some View {
        let value = display ?? choices.choices.first { $0.value == selection.wrappedValue }?.title ?? title
        WorkbenchMenu(title, keyboardFocusable: true) {
            WorkbenchPickerOptions(title, selection: selection) { choices }
        } label: {
            HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                Text(verbatim: value).lineLimit(2).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down")
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).accessibilityHidden(true)
            }
            .padding(.vertical, WorkbenchDesign.Space.compactInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title).accessibilityValue(value).help(value)
    }
}

/// WorkbenchValueSlider owns drag cancellation and commits in the unit interval.
struct WorkbenchSettingSlider: View {
    let title: String
    let value: Double
    var range: ClosedRange<Double> = 0...1
    var preview: (Double?) -> Void = { _ in }
    let commit: (Double) -> Void
    @Environment(\.chatDisplayPreferences) private var preferences

    var body: some View {
        let span = range.upperBound - range.lowerBound
        let points = CGFloat(preferences.textPointSize)
        WorkbenchValueSlider(value: (value - range.lowerBound) / span, label: title,
            preview: { candidate in preview(candidate.map { range.lowerBound + $0 * span }) },
            commit: { commit(range.lowerBound + $0 * span) })
            .frame(maxWidth: points * 14, minHeight: max(WorkbenchDesign.Height.tab, points * 1.5))
    }
}
