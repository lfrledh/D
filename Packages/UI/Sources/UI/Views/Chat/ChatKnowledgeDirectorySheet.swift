import DWorkbench
import SwiftUI

/// The caller retains the selected security scope until this sheet closes.
struct ChatKnowledgeDirectorySheet: View {
    @Environment(\.dLanguageStore) private var language
    let inventory: ChatKnowledgeDirectoryInventory
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    let importEntries: ([ChatKnowledgeDirectoryInventory.Entry]) async throws -> Void
    let close: () -> Void
    @State private var selected = Set<URL>()
    @State private var importing = false
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    Text(workflowText(copyLanguage, "chat.knowledgeDirectorySheet.onlySelectedDirectFilesAreImportedFoldersLinksAndUnsupported"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    ForEach(inventory.entries) { entry in
                        let checked = selected.contains(entry.url)
                        Toggle(entry.name + " · \(entry.byteCount) B", isOn: Binding(get: { checked }, set: {
                            if $0 { selected.insert(entry.url) } else { selected.remove(entry.url) }
                        }))
                        .toggleStyle(WorkbenchCheckboxStyle())
                        .fontWeight(checked ? .semibold : .regular)
                        .help(entry.name).disabled(importing)
                    }
                    ForEach(inventory.excluded, id: \.self) { Text($0).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                    if let issue {
                        Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language))
                            .foregroundStyle(.red).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                if importing { ProgressView().controlSize(.small) }
                Button(workflowText(copyLanguage, "chat.knowledgeDirectorySheet.importSelectedCopies")) {
                    importing = true; issue = nil
                    let entries = inventory.entries.filter { selected.contains($0.url) }
                    Task { @MainActor in
                        defer { importing = false }
                        // Remove each completed item before a later failure. Retrying the
                        // remaining selection must not import successful copies again.
                        for entry in entries {
                            do { try await importEntries([entry]); selected.remove(entry.url) }
                            catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:]; break }
                        }
                    }
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(importing || selected.isEmpty)
            }
        }.workbenchSheetTextPadding()
            .workbenchCloseProtection(isDirty: !selected.isEmpty, isSaving: importing).interactiveDismissDisabled(importing)
    }
}
