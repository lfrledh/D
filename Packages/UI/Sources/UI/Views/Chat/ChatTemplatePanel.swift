import SwiftUI
import DWorkbench
import DInference

/// Explicit CPU preview, never runs or installs a language model.
struct ChatTemplatePanel: View {
    let chat: ChatController
    let sessionID: UUID
    @Environment(\.chatDisplayPreferences) private var preferences
    @State private var result: TextTemplatePreview?
    @State private var error: String? { didSet { errorCode = nil; errorArguments = [:] } }
    @State private var errorCode: String?
    @State private var errorArguments: [String: String] = [:]
    @State private var task: Task<Void, Never>?
    @Environment(\.dLanguageStore) private var language
    private var supportsPreview: Bool {
        guard let node = chat.state.sessions.first(where: { $0.id == sessionID })?.configuration else { return false }
        return WorkflowModelRoutes.supportsTemplatePreview(node.operationID)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(language, "chat.templatePanel.templateAndTokenPreview")).font(.headline)
            Text(workflowText(language, supportsPreview
                               ? "chat.templatePanel.readsTheInstalledTokenizerOnlyMediaPlaceholdersPrecedeVisionProcessing"
                               : "workflow.issue.templateModelRequired"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            VStack(alignment: .leading, spacing: 0) {
                WorkbenchActionRow(workflowText(language, "chat.templatePanel.previewCurrentRequest"), icon: "doc.text.magnifyingglass", opens: false) {
                    error = nil; result = nil
                    task = Task { @MainActor in
                        defer { task = nil }
                        do { result = try await chat.previewTemplate(sessionID: sessionID) }
                        catch is CancellationError {} catch { self.error = error.localizedDescription; errorCode = ChatToolIssue.code(error); errorArguments = ChatToolIssue.arguments(error) ?? [:] }
                    }
                }.disabled(task != nil || !supportsPreview).accessibilityIdentifier("chat-preview-template")
                if task != nil {
                    WorkbenchDivider()
                    WorkbenchActionRow(workflowText(language, "chat.templatePanel.cancelPreview"), icon: "stop", opens: false) { task?.cancel() }
                }
                WorkbenchDivider()
                WorkbenchActionRow(workflowText(language, "chat.templatePanel.useModelTemplate"), icon: "arrow.uturn.backward", opens: false) {
                    do {
                        guard var node = chat.state.sessions.first(where: { $0.id == sessionID })?.configuration else { return }
                        guard node.parameters["chatTemplateOverride"] != nil else { result = nil; return }
                        node.parameters["chatTemplateOverride"] = .text("")
                        try chat.updateConfiguration(node, sessionID: sessionID); result = nil
                    } catch { self.error = error.localizedDescription; errorCode = ChatToolIssue.code(error); errorArguments = ChatToolIssue.arguments(error) ?? [:] }
                }.disabled(task != nil || !supportsPreview)
            }
            if let error { Text(ChatErrorText.display(error, code: errorCode, arguments: errorArguments, language: language)).foregroundStyle(.red).textSelection(.enabled) }
            if let result {
                DisclosureGroup(workflowText(language, "chat.templatePanel.installedSource")) {
                    WorkbenchScrollView { Text(result.sourceTemplate).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: CGFloat(preferences.textPointSize) * 16)
                }
                DisclosureGroup(workflowText(language, "chat.templatePanel.renderedRequest")) {
                    WorkbenchScrollView { Text(result.renderedTemplate).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: CGFloat(preferences.textPointSize) * 16)
                }
                Text(workflowText(language, "chat.templatePanel.templateTokens") + String(result.templateTokenIDs.count))
                Text(result.diagnostics.joined(separator: "\n")).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
            }
        }.onChange(of: chat.state.sessions.first(where: { $0.id == sessionID })) { _, _ in
            task?.cancel(); result = nil; error = nil
        }.onDisappear { task?.cancel() }
    }
}
