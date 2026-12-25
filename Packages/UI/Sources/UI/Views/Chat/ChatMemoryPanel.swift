import AppKit
import DWorkbench
import SwiftUI

/// Uses frozen provenance from the displayed revision; it does not recapture
/// a possibly changed chat path when the panel redraws.
struct ChatProvenancePresentation {
    enum Origin: Equatable {
        case manual
        case auxiliary(UUID)
        case chat
    }

    let revision: UInt64
    let scope: ChatMemoryScope?
    let origin: Origin
    let source: ChatContextSource?

    init(summary: ChatContextSummary) {
        revision = summary.revision
        scope = nil
        origin = summary.auxiliaryAttemptID.map { .auxiliary($0) } ?? .manual
        source = summary.source
    }

    init(memory: ChatMemoryEntry) {
        revision = memory.revision
        scope = memory.scope
        switch memory.source {
        case .manual: origin = .manual; source = nil
        case .chat(let captured): origin = .chat; source = captured
        }
    }
}

/// Explicit, versioned context changes. Ordinary browsing never starts model work.
struct ChatMemoryPanel: View {
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var colorScheme
    let chat: ChatController
    let session: ChatSession
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    @State private var summaryText = ""
    @State private var memoryText = ""
    @State private var personal = false
    @State private var editingSummary: UUID?
    @State private var editingMemory: ChatMemoryEntry?
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    @State private var pendingDeactivation: ChatMemoryEntry?
    private var summaries: [ChatContextSummary] {
        Dictionary(grouping: session.contextSummaries ?? [], by: \.id).values.compactMap { $0.max { $0.revision < $1.revision } }.sorted { $0.createdAt < $1.createdAt }
    }
    private var memories: [ChatMemoryEntry] {
        Dictionary(grouping: (chat.state.memoryEntries ?? []).filter { $0.scope != .personal } + chat.personalMemories, by: \.id).values
            .compactMap { $0.max { $0.revision < $1.revision } }.sorted { $0.createdAt < $1.createdAt }
    }
    var body: some View {
        let pointSize = CGFloat(preferences.textPointSize)
        DisclosureGroup(workflowText(copyLanguage, "chat.memoryPanel.summariesAndMemory")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(workflowText(copyLanguage, "chat.memoryPanel.summariesReplaceOnlyReviewedContextOriginalsRemainMemoryIsOff"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                ChatAssistancePanel(chat: chat, session: session, section: .summary, wording: wording)
                ForEach(summaries) { summary in
                    let provenance = ChatProvenancePresentation(summary: summary)
                    Toggle(workflowText(copyLanguage, "chat.memoryPanel.summaryRevision", arguments: ["revision": String(provenance.revision)]), isOn: Binding(get: { summary.enabled }, set: { value in
                        change { try chat.setSummaryEnabled(summary.id, enabled: value, sessionID: session.id) }
                    }))
                    provenanceDetails(provenance)
                    Text(summary.text).lineLimit(4).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                    WorkbenchActionRow(workflowText(copyLanguage, "chat.memoryPanel.editANewRevision"), icon: "pencil", opens: false) { summaryText = summary.text; editingSummary = summary.id }
                }
                NativeTextEditor(value: summaryText, editEpoch: 0, isEditable: true,
                    accessibilityIdentifier: "chat-summary-editor", onEdit: { summaryText = $0 },
                    pointSize: pointSize, contentHeight: chatEditorHeightRange(pointSize: pointSize),
                    transparentBackground: true, foregroundColor: NSColor(preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor))
                    .fixedSize(horizontal: false, vertical: true).workbenchInputSurface()
                WorkbenchActionRow(editingSummary == nil ? workflowText(copyLanguage, "chat.memoryPanel.saveReviewedSummary") : workflowText(copyLanguage, "chat.memoryPanel.saveSummaryRevision"), icon: "checkmark", opens: false) {
                    change { try chat.writeSummary(text: summaryText, sessionID: session.id, replacingID: editingSummary); summaryText = ""; editingSummary = nil }
                }.disabled(summaryText.isEmpty || chat.isRunning)
                    .help(workflowText(copyLanguage, editingSummary == nil ? "chat.memoryPanel.summariesReplaceOnlyReviewedContextOriginalsRemainMemoryIsOff" : "chat.memoryPanel.editSummaryHelp"))
                if !chat.isTemporary {
                WorkbenchDivider()
                Text(workflowText(copyLanguage, "chat.memoryPanel.permissionHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                ChatAssistancePanel(chat: chat, session: session, section: .memory, wording: wording)
                Toggle(workflowText(copyLanguage, "chat.memoryPanel.usePersonalMemories"), isOn: scopeBinding(.personal))
                if let id = chat.projectIdentity { Toggle(workflowText(copyLanguage, "chat.memoryPanel.useThisProjectSMemories"), isOn: scopeBinding(.project(id))) }
                ForEach(memories) { entry in
                    let provenance = ChatProvenancePresentation(memory: entry)
                    VStack(alignment: .leading) {
                        Text(entry.text)
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        provenanceDetails(provenance)
                        if entry.forgottenAt == nil {
                            HStack {
                                Toggle(workflowText(copyLanguage, "chat.memoryPanel.enabled"), isOn: Binding(get: { entry.enabled }, set: { value in
                                    write { try entry.settingEnabled(value) }
                                })).disabled(entry.acceptance != .accepted)
                                if entry.acceptance == .suggested {
                                    Button(workflowText(copyLanguage, "chat.memoryPanel.confirmMemory")) { write { try entry.approved() } }
                                }
                                Spacer(minLength: 0)
                                let more = workflowText(language, "chat.clarity.more")
                                WorkbenchMenu(more) {
                                    WorkbenchMenuAction(CommonText.edit.text(copyLanguage)) {
                                        editingMemory = entry; memoryText = entry.text; personal = entry.scope == .personal
                                    }
                                    WorkbenchMenuAction(workflowText(copyLanguage, "chat.memoryPanel.forget")) {
                                        pendingDeactivation = entry
                                    }
                                } label: { Image(systemName: "ellipsis") }
                                    .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                                    .help(more).accessibilityLabel(more)
                            }
                        } else { Text(workflowText(copyLanguage, "chat.MemoryPanel.Forgottenretainedonlyashistory")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                    }
                }
                WorkbenchPicker(workflowText(copyLanguage, "chat.memoryPanel.saveScope"), selection: $personal) {
                    WorkbenchChoice(workflowText(copyLanguage, "chat.memoryPanel.scopeProjectChoice"), value: false)
                    WorkbenchChoice(workflowText(copyLanguage, "chat.memoryPanel.scopePersonalChoice"), value: true)
                }.disabled(editingMemory != nil)
                NativeTextEditor(value: memoryText, editEpoch: 0, isEditable: true,
                    accessibilityIdentifier: "chat-memory-editor", onEdit: { memoryText = $0 },
                    pointSize: pointSize, contentHeight: chatEditorHeightRange(pointSize: pointSize),
                    transparentBackground: true, foregroundColor: NSColor(preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor))
                    .fixedSize(horizontal: false, vertical: true).workbenchInputSurface()
                WorkbenchActionRow(workflowText(copyLanguage, "chat.memoryPanel.saveMemory"), icon: "checkmark", opens: false) {
                    write(clearEditor: true) {
                        if let editingMemory { return try editingMemory.edited(text: memoryText) }
                        guard let projectID = chat.projectIdentity else { throw WorkflowIssue("项目尚未准备。", code: "chat.error.projectNotReady") }
                        return try .manual(text: memoryText, scope: personal ? .personal : .project(projectID))
                    }
                }.disabled(memoryText.isEmpty)
                } else { Text(workflowText(copyLanguage, "chat.memoryPanel.temporaryChatDoesNotReadOrWriteLongTermMemory")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) }
            }.padding(.top, 6)
        }.workbenchConfirmation(workflowText(copyLanguage, "close04.chat.stopMemoryQuestion"), isPresented: Binding(
            get: { pendingDeactivation != nil }, set: { if !$0 { pendingDeactivation = nil } })) {
            Button(workflowText(copyLanguage, "chat.memoryPanel.deactivateCancel"), role: .cancel) {
                pendingDeactivation = nil
            }.keyboardShortcut(.cancelAction)
            Button(workflowText(copyLanguage, "close04.chat.stopMemory")) {
                guard let captured = pendingDeactivation else { return }
                pendingDeactivation = nil
                write { try captured.forgotten() }
            }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
        } message: {
            Text(workflowText(copyLanguage, "chat.memoryPanel.deactivateHelp"))
        }
    }
    @ViewBuilder private func provenanceDetails(_ value: ChatProvenancePresentation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            switch value.origin {
            case .manual: Text(workflowText(copyLanguage, "chat.memoryPanel.originManual"))
            case .auxiliary, .chat: Text(workflowText(copyLanguage, "chat.memoryPanel.originModel"))
            }
            if let source = value.source {
                if let name = chat.memorySourceConversationName(source.sessionID) {
                    Text(workflowText(copyLanguage, "chat.memoryPanel.sourceConversation", arguments: ["name": name]))
                } else {
                    Text(workflowText(copyLanguage, "chat.memoryPanel.sourceUnavailable"))
                }
                Text(workflowText(copyLanguage, "chat.memoryPanel.sourceMessageCount", arguments: ["count": String(source.coveredMessageIDs.count)]))
            }
            DisclosureGroup(CommonText.technicalInformation.text(copyLanguage)) {
                Text(workflowText(copyLanguage, "chat.memoryPanel.revision") + " \(value.revision)")
                if let scope = value.scope {
                    switch scope {
                    case .personal: Text(workflowText(copyLanguage, "chat.memoryPanel.scopePersonal"))
                    case .project(let id): Text(workflowText(copyLanguage, "chat.memoryPanel.scopeProject") + id.uuidString)
                    }
                }
                if case .auxiliary(let id) = value.origin {
                    Text(workflowText(copyLanguage, "chat.memoryPanel.originAuxiliaryAttempt") + id.uuidString)
                }
                if let source = value.source {
                    Text(workflowText(copyLanguage, "chat.memoryPanel.sourceChat") + source.sessionID.uuidString)
                    Text(workflowText(copyLanguage, "chat.memoryPanel.sourceLeaf") + source.selectedLeafID.uuidString)
                    Text(source.sha256)
                    ForEach(source.coveredMessageIDs, id: \.self) { Text($0.uuidString) }
                }
            }
        }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).textSelection(.enabled)
    }
    private func scopeBinding(_ scope: ChatMemoryScope) -> Binding<Bool> {
        Binding(get: { session.memoryScopes?.contains(scope) == true }, set: { value in
            change { var values = session.memoryScopes ?? []; values.removeAll { $0 == scope }; if value { values.append(scope) }; try chat.setMemoryScopes(values, sessionID: session.id) }
        })
    }
    private func change(_ action: () throws -> Void) { do { try action(); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
    private func write(clearEditor: Bool = false, _ value: () throws -> ChatMemoryEntry) {
        do {
            let entry = try value(), capturedText = memoryText
            Task { @MainActor in
                do { try await chat.writeMemory(entry); if clearEditor && memoryText == capturedText { memoryText = ""; editingMemory = nil }; issue = nil }
                catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
            }
        } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
}
