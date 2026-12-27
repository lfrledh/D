import DWorkbench
import SwiftUI
import os

/// Preview state stays inside the shared control; only release reaches the owner.
struct WorkbenchCategoryPicker: View {
    let selection: QuickCategory
    let owner: ObjectIdentifier
    let enabled: Bool
    let onSelect: (QuickCategory) -> Void
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        WorkbenchGlassSegments(title: workflowText(language, "refinement.shell.category"),
            selection: Binding(get: { selection }, set: onSelect),
            choices: QuickCategory.allCases.map { ($0, workflowText(language, "quick.category.\($0.rawValue)", fallback: $0.rawValue)) },
            identifiers: QuickCategory.allCases.map { "quick-category-\($0.rawValue)" },
            owner: AnyHashable(owner), standard: true, trackThickness: WorkbenchDesign.Height.control, compactNavigation: true)
            .frame(width: WorkbenchDesign.Shell.navContextWidth).disabled(!enabled).accessibilityIdentifier("quick-category")
    }
}
