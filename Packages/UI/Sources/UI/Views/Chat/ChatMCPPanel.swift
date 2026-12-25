import DWorkbench
import SwiftUI

/// A per-conversation explicit client, not automatic model tool execution.
struct ChatMCPPanel: View {
    @Environment(\.dLanguageStore) private var language
    let chat: ChatController
    let session: ChatSession
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    @Environment(\.chatDisplayPreferences) private var preferences
    @State private var endpoint = ""
    @State private var tool = ""
    @State private var arguments = "{}"
    @State private var permission = false
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueArguments: [String: String] = [:]
    @State private var issueCode: String?
    private var ownsConnection: Bool { chat.mcpSessionID == session.id }
    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                Text(workflowText(copyLanguage, "chat.mCPPanel.externalToolsMCP")).font(.headline)
                ChatSettingField(title: workflowText(copyLanguage, "chat.mCPPanel.address"), text: $endpoint)
                    .disabled(chat.mcpSessionID != nil)
                DisclosureGroup(workflowText(copyLanguage, "chat.mCPPanel.technical")) {
                    Text(workflowText(copyLanguage, "chat.mCPPanel.streamableHTTPHTTPSOrLocalLoopbackOnlyNoLoginCredential")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                ChatSettingSwitch(title: workflowText(copyLanguage, "chat.mCPPanel.allowThisConnectionAndSendTheExplicitlyEnteredArguments"), isOn: $permission)
                    .onChange(of: permission) { _, value in if !value && ownsConnection { Task { await chat.disconnectMCP() } } }
                VStack(alignment: .leading, spacing: 0) {
                    WorkbenchActionRow(workflowText(copyLanguage, "chat.mCPPanel.connectAndListTools"), icon: "link", opens: false) {
                        let captured = endpoint
                        Task { do { try await chat.connectMCP(endpoint: captured, sessionID: session.id, permitted: permission); issue = nil; issueCode = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
                    }.disabled(!permission || chat.mcpSessionID != nil || chat.isToolRunning)
                        .help(workflowText(copyLanguage, "chat.mCPPanel.connectHelp"))
                    if ownsConnection {
                        WorkbenchDivider()
                        WorkbenchActionRow(workflowText(copyLanguage, "chat.mCPPanel.stopDisconnect"), icon: "stop", opens: false) { Task { await chat.disconnectMCP() } }
                            .help(workflowText(copyLanguage, "chat.mCPPanel.disconnectHelp"))
                    }
                }
                if let owner = chat.mcpSessionID, owner != session.id {
                    Text(workflowText(copyLanguage, "chat.MCPPanel.AnotherconversationownstheconnectionReturnthereto")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                }
                if ownsConnection {
                    Text(chatConnectionText(chat.mcpStatus, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                    WorkbenchPicker(workflowText(copyLanguage, "chat.mCPPanel.selectATool"), selection: $tool) {
                        WorkbenchChoice(workflowText(copyLanguage, "chat.mCPPanel.selectATool"), value:"")
                        WorkbenchChoiceForEach(chat.mcpTools, id: \.name) { WorkbenchChoice($0.title ?? $0.name, value:$0.name) }
                    }.help(chat.mcpTools.first(where: { $0.name == tool })?.title ?? tool)
                    if let selected = chat.mcpTools.first(where: { $0.name == tool }) {
                        if let description = selected.description { Text(description).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) }
                        DisclosureGroup(workflowText(copyLanguage, "chat.mCPPanel.declaredArgumentsUntrustedServerData")) {
                            Text(selected.inputSchemaJSON).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                        }
                        TextEditor(text: $arguments).font(.body.monospaced()).frame(minHeight: CGFloat(preferences.textPointSize) * 7, maxHeight: CGFloat(preferences.textPointSize) * 12).workbenchInputSurface()
                            .accessibilityLabel(workflowText(copyLanguage, "chat.mCPPanel.mCPArgumentsJSON"))
                        WorkbenchActionRow(workflowText(copyLanguage, "chat.mCPPanel.sendTheseArgumentsAndCallTool"), icon: "play", opens: false) {
                            guard case .connected(let address) = chat.mcpStatus else { return }
                            let request = ChatToolRequest.mcp(endpoint: address, tool: selected.name, argumentsJSON: arguments)
                            Task { do { try await chat.executeTool(request, sessionID: session.id, mcpPermission: permission); issue = nil; issueCode = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
                        }.disabled(!permission || chat.isToolRunning || chat.isMCPConnecting)
                            .help(workflowText(copyLanguage, "chat.mCPPanel.runHelp"))
                    }
                }
                if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled) }
                Text(workflowText(copyLanguage, "chat.MCPPanel.Resultsappearintaskresultsbelowtheyenter")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            }.padding(.top, 6)
        }.onAppear { endpoint = session.mcpEndpoint ?? "" }
    }
}
