import DWorkbench
import SwiftUI

/// Display only. The caller owns selection, the exact installation or recipe,
/// and the distinction between file status, registration and run readiness.
struct ModelSummaryRow: View {
    let name: String
    let descriptor: ModelNodeDescriptor?
    var fallbackPurpose: String = ""
    let bytes: UInt64?
    let status: String
    var selected = false
    @Environment(\.dLanguageStore) private var language

    private var purpose: String {
        let summary = descriptor.map { ModelNodeUILocalization.summary($0, language: language) } ?? ""
        if !summary.isEmpty && summary != name { return summary }
        if !fallbackPurpose.isEmpty && fallbackPurpose != name { return fallbackPurpose }
        return workflowText(language, "model.spec.unrecorded")
    }

    private var title: some View {
        let spec = ModelSpecificationPresentation(descriptor: descriptor, language: language)
        let parameters = spec.parameterLabel + ": " + spec.parameterValue
        let precision = spec.precisionLabel + ": " + spec.precisionValue
        return Text(name).workbenchSheetFont(WorkbenchDesign.Font.body, weight: selected ? .semibold : .medium)
            .lineLimit(2).help([name, parameters, precision].joined(separator: "\n"))
    }

    private func byteCount(_ size: String) -> some View {
        Text(size).workbenchSheetFont(WorkbenchDesign.Font.caption)
            .monospacedDigit().foregroundStyle(.workbenchDetail)
    }

    var body: some View {
        let summary = purpose
        let size = bytes.flatMap { $0 > 0 ? ModelLibraryModel.formatBytes($0) : nil }
            ?? workflowText(language, "files.unknown")
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchDesign.Space.gap) {
                    title
                    Spacer(minLength: 0)
                    byteCount(size)
                }
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    title
                    byteCount(size)
                }
            }
            Text(summary).workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail).lineLimit(2).help(summary)
            if !status.isEmpty {
                Text(status).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: selected ? .semibold : .regular)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
