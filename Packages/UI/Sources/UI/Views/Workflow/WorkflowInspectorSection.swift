import SwiftUI

struct WorkflowInspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            Text(title).font(.system(size: WorkbenchDesign.Font.caption, weight: .semibold))
                .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.top, WorkbenchDesign.Space.compactInset)
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) { content }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.block)
                .background(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.block),
                            in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
