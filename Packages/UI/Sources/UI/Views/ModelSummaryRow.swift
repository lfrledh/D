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
    var showsUnknownSize = true
    @Environment(\.dLanguageStore) private var language

    // Download IDs, workflow identities and descriptor IDs differ. Use the same
    // exact route as the detail sheet, including prepared video and pitch.
    private static let purposeKeys: [String: String] = {
        var keys: [String: String] = [:]
        for entry in (try? ModelCatalog.entries()) ?? [] where WorkbenchModelAvailability.offers(catalogID: entry.id) {
            guard let descriptor = ModelAcquisitionInformation.descriptor(entry) else { continue }
            keys[descriptor.id] = "modelManagement.catalog." + entry.id + ".purpose"
        }
        return keys
    }()

    static func purpose(for descriptor: ModelNodeDescriptor, language: UILanguageStore?) -> String? {
        guard let key = purposeKeys[descriptor.id], ModelNodeUILocalization.isCanonical(descriptor) else { return nil }
        return workflowText(language, key, fallback: ModelNodeUILocalization.summary(descriptor, language: language))
    }

    private var originalPurpose: String {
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
        let purpose = descriptor.flatMap { Self.purpose(for: $0, language: language) }
        let summary = purpose ?? originalPurpose
        let size = bytes.flatMap { $0 > 0 ? ModelLibraryModel.formatBytes($0) : nil }
            ?? (showsUnknownSize ? workflowText(language, "files.unknown") : nil)
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchDesign.Space.gap) {
                    title
                    Spacer(minLength: 0)
                    if let size { byteCount(size) }
                }
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    title
                    if let size { byteCount(size) }
                }
            }
            Text(summary).workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail).lineLimit(purpose == nil ? 2 : nil).help(summary)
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
