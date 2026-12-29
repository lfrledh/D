import AppKit
import DWorkbench
import SwiftUI

struct WorkflowTechnicalDetails: View {
    let value: String
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        DisclosureGroup(metadataText(language, "technicalDetails")) {
            Text(value).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
            Button(metadataText(language, "copyDetails")) {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
            }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
        }.workbenchSheetFont(WorkbenchDesign.Font.caption)
    }
}
