import DWorkbench
import SwiftUI

/// A view onto the existing project chat owner. It has no independent asset store.
struct ChatKnowledgePanel: View {
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    let chat: ChatController
    let session: ChatSession
    let quote: (UUID) -> Void
    let importDocuments: () -> Void
    let importDirectory: () -> Void
    let preview: (WorkflowAssetReference) -> Void
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    @State private var showingHelp = false
    @State private var showingPersonal = false
    @State private var query = ""
    @State private var result: ChatKnowledgeSearchResult?
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    @State private var task: Task<Void, Never>?
    @State private var ticket: UUID?
    @State private var rerankBudget = "512"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            let documents = chat.state.knowledgeDocuments ?? []
            if !documents.isEmpty {
                VStack(spacing: 0) {
                    ForEach(documents) { document in
                        if document.id != documents.first?.id { WorkbenchDivider() }
                        documentRow(document)
                    }
                }.modifier(ChatContentBlock())
            }
            searchField
            Text(workflowText(language, "close04.chat.citeHint"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                .padding(.horizontal, WorkbenchDesign.Space.block)
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).foregroundStyle(.red).textSelection(.enabled) }
                if let result {
                    if result.excerpts.count > 1 {
                        VStack(alignment: .leading) {
                            let budget = workflowText(copyLanguage, "chat.knowledgePanel.rankingOutputLimit")
                            LabeledContent(budget) {
                                TextField(budget, text: $rerankBudget).labelsHidden().multilineTextAlignment(.trailing)
                            }
                            WorkbenchActionRow(workflowText(copyLanguage, "chat.knowledgePanel.reorderWithSelectedModel"),
                                icon: "arrow.up.arrow.down", opens: false) { reorder(result) }
                                .disabled(task != nil || chat.isRerankingKnowledge || Int(rerankBudget) == nil || session.configuration == nil)
                            Text(workflowText(copyLanguage, "chat.knowledgePanel.explicitLocalInferenceOnlyOrderingChangesSourcesAreNotAdopted"))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        }
                    }
                    ForEach(result.issues, id: \.sourceID) { failure in
                        VStack(alignment: .leading) {
                            Text(failure.name).fontWeight(.semibold)
                            WorkbenchIssueText(raw: failure.diagnostic, key: failure.code ?? "chat.knowledgePanel.sourceReadFailed", arguments: failure.arguments)
                        }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
                    }
                    if result.excerpts.isEmpty { Text(workflowText(copyLanguage, "chat.knowledgePanel.noMatchingExcerpt")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                    ForEach(result.excerpts) { excerpt in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(excerpt.name + position(excerpt)).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .bold)
                            Text(excerpt.text).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                            VStack(spacing: 0) {
                                WorkbenchActionRow(workflowText(language, "close04.chat.cite"), icon: "quote.bubble", opens: false) {
                                    change {
                                        var chosen = chat.state.sessions.first { $0.id == session.id }?.knowledgeExcerpts ?? []
                                        if !chosen.contains(where: { $0.id == excerpt.id }) { chosen.append(excerpt) }
                                        try chat.useKnowledgeExcerpts(chosen, sessionID: session.id)
                                    }
                                }
                                WorkbenchDivider()
                                WorkbenchActionRow(workflowText(language, "chat.knowledgePanel.original"), icon: "doc.text") {
                                    preview(excerpt.source)
                                }
                            }.modifier(ChatContentBlock())
                        }.padding(.vertical, 6)
                    }
                }
                if chat.pendingKnowledgeRerankSaveID != nil {
                    Button(workflowText(copyLanguage, "chat.knowledgePanel.retrySavingRawOrderingNoInference")) {
                        Task { do { try await chat.retryKnowledgeRerankSave() } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
                    }.disabled(chat.isRerankingKnowledge)
                        .help(workflowText(copyLanguage, "chat.knowledgePanel.retrySaveHelp"))
                }
                if let last = session.knowledgeReranks?.last {
                    DisclosureGroup(workflowText(copyLanguage, "chat.knowledgePanel.lastModelOrdering")) {
                        Text(workflowText(language, "chat.ordering.status." + last.status.rawValue)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        Text(last.query).textSelection(.enabled)
                        if let issue = last.issue { Text(ChatErrorText.display(issue, code: last.issueCode, arguments: last.issueArguments ?? [:], language: language)).foregroundStyle(.red) }
                        Text(last.node.operationID).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        if let output = last.output { Button(workflowText(copyLanguage, "chat.knowledgePanel.rawOutput")) { preview(output) } }
                    }
                }
                ForEach(session.knowledgeExcerpts ?? []) { excerpt in
                    HStack {
                        Text(workflowText(copyLanguage, "chat.knowledgePanel.nextRequest") + excerpt.name + position(excerpt)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        Spacer(minLength: 0)
                        let actions = workflowText(language, "chat.knowledgePanel.sourceActions")
                        WorkbenchMenu(actions) {
                            WorkbenchMenuAction(workflowText(copyLanguage, "baseline02.ui.label.remove")) {
                                change { try chat.useKnowledgeExcerpts((session.knowledgeExcerpts ?? []).filter { $0.id != excerpt.id }, sessionID: session.id) }
                            }
                        } label: { Image(systemName: "ellipsis") }
                            .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                            .help(actions).accessibilityLabel(actions + " · " + excerpt.name)
                    }
                }
            }.padding(.top, 6)
        }.accessibilityIdentifier("chat-knowledge-panel")
            .onDisappear { stop() }
    }
    private var canCopyPersonal: Bool { !chat.ownsPersonalMemory && !chat.isTemporary }

    private var header: some View {
        let help = workflowText(language, "chat.knowledgePanel.howMatchingWorks")
        let add = workflowText(language, "chat.knowledgePanel.addDocuments")
        return HStack(spacing: WorkbenchDesign.Space.compactInset) {
            Text(CommonText.references.text(language)).fontWeight(.semibold)
            Spacer(minLength: 0)
            Button { showingHelp.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                .help(help).accessibilityLabel(help)
                .workbenchPopover(isPresented: $showingHelp, title: help) {
                    Text(workflowText(language, "chat.knowledgePanel.matchesKeywordsLexicallyItIsNotVectorSearchSelectingA"))
                        .fixedSize(horizontal: false, vertical: true).padding(WorkbenchDesign.Space.contentInset)
                }
            WorkbenchMenu(add, keyboardFocusable: true) {
                WorkbenchMenuAction(workflowText(language, "close04.chat.addFiles"), systemImage: "doc", action: importDocuments)
                WorkbenchMenuAction(workflowText(language, "close04.chat.addFolder"), systemImage: "folder", action: importDirectory)
                if canCopyPersonal {
                    WorkbenchMenuAction(workflowText(language, "chat.knowledgePanel.personalCollectionExplicitCopies") + "…", systemImage: "books.vertical") {
                        showingPersonal = true
                    }.disabled(task != nil)
                }
            } label: { Image(systemName: "plus") }
                .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                .help(add).accessibilityLabel(add).accessibilityIdentifier("chat-knowledge-add")
        }
        .padding(.leading, WorkbenchDesign.Space.block)
        .workbenchSheet(isPresented: $showingPersonal,
            title: workflowText(language, "chat.knowledgePanel.personalCollectionExplicitCopies"), size: .read) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    Text(workflowText(language, "chat.knowledgePanel.chooseSourcesToCopyIntoThisProjectExistingProjectCopies"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    if canCopyPersonal {
                        ForEach(chat.personalKnowledgeDocuments) { item in
                            WorkbenchActionRow(item.material.name, icon: "doc", opens: false) {
                                guard canCopyPersonal, task == nil, chat.state.selectedSessionID == session.id else { return }
                                showingPersonal = false
                                copy(item.id, toPersonal: false)
                            }.help(item.material.name).disabled(task != nil)
                        }
                    }
                }.padding(WorkbenchDesign.Space.groupInset)
            }
        }
    }

    private func documentRow(_ document: ChatKnowledgeDocument) -> some View {
        let name = document.material.name
        let checked = session.knowledgeScope?.contains(document.id) == true
        let actions = workflowText(language, "chat.knowledgePanel.sourceActions")
        return HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Image(systemName: "doc").accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.middle).help(name)
                .fontWeight(checked ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
            WorkbenchMenu(actions) {
                WorkbenchMenuAction(workflowText(copyLanguage, "chat.sourceOriginal")) { preview(document.material.reference) }
                WorkbenchMenuAction(workflowText(copyLanguage, "chat.quoteSelection")) { quote(document.id) }
                if canCopyPersonal {
                    WorkbenchMenuDivider()
                    WorkbenchMenuAction(workflowText(copyLanguage, "chat.knowledgePanel.copyToPersonalCollection")) { copy(document.id, toPersonal: true) }
                        .disabled(task != nil)
                }
                WorkbenchMenuDivider()
                WorkbenchMenuAction(workflowText(copyLanguage, chat.ownsPersonalMemory ? "chat.knowledgePanel.removePersonal" : "chat.knowledgePanel.removeFromSearchCollection"), role: .destructive) {
                    change { try chat.removeKnowledgeDocument(document.id) }
                }.help(workflowText(copyLanguage, "chat.knowledgePanel.removeHelp"))
            } label: { Image(systemName: "ellipsis") }
                .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                .help(actions).accessibilityLabel(actions + " · " + name)
            Toggle(isOn: Binding(get: { checked }, set: { enabled in
                change {
                    var scope = session.knowledgeScope ?? []
                    scope.removeAll { $0 == document.id }
                    if enabled { scope.append(document.id) }
                    try chat.setKnowledgeScope(scope, sessionID: session.id)
                }
            })) { EmptyView() }
                .toggleStyle(WorkbenchCheckboxStyle()).accessibilityLabel(name).help(name)
        }
        .padding(.horizontal, WorkbenchDesign.Space.contentInset)
        .frame(minHeight: WorkbenchDesign.Height.row)
        .background(preferences.resolvedAppearance.palette(for: scheme).ink(checked ? WorkbenchDesign.Ink.listSelected : 0),
            in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
    }

    private var searchField: some View {
        let prompt = workflowText(language, "close04.chat.search")
        return HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField(prompt, text: $query)
                .textFieldStyle(.plain)
                .help(prompt).accessibilityIdentifier("chat-knowledge-query")
                .onSubmit {
                    guard task == nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    search()
                }
            if task != nil {
                let stopTitle = workflowText(language, "chat.knowledgePanel.stopSearch")
                ProgressView().controlSize(.mini)
                Button(action: stop) { Image(systemName: "stop.fill") }
                    .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                    .help(stopTitle).accessibilityLabel(stopTitle)
            }
        }
        .padding(.horizontal, WorkbenchDesign.Space.contentInset)
        .padding(.vertical, WorkbenchDesign.Space.compactInset)
        .frame(minHeight: WorkbenchDesign.Height.composerControl)
        .workbenchInputSurface()
    }

    private func position(_ excerpt: ChatKnowledgeExcerpt) -> String {
        if let page = excerpt.page { return workflowText(copyLanguage, "chat.knowledgePanel.page") + String(page) }
        if let line = excerpt.line { return workflowText(copyLanguage, "chat.knowledgePanel.line") + String(line) }
        return " · UTF-16 \(excerpt.utf16Offset)"
    }
    private func change(_ action: () throws -> Void) {
        do { try action(); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
    private func stop() {
        task?.cancel(); task = nil; ticket = nil
        if chat.rerankingSessionID == session.id { Task { await chat.cancelKnowledgeRerank() } }
    }
    private func copy(_ id: UUID, toPersonal: Bool) {
        guard task == nil else { return }
        let current = UUID(); ticket = current; issue = nil
        task = Task { @MainActor in
            defer { if ticket == current { task = nil } }
            do { try await chat.copyKnowledgeDocument(id, toPersonal: toPersonal) }
            catch { if ticket == current { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
        }
    }
    private func reorder(_ source: ChatKnowledgeSearchResult) {
        guard let budget = Int(rerankBudget), task == nil else { return }
        let current = UUID(), owner = session.id, input = query
        ticket = current; issue = nil
        task = Task { @MainActor in
            defer { if ticket == current { task = nil } }
            do {
                let ordered = try await chat.rerankKnowledge(source.excerpts, query: input, sessionID: owner, maximumOutputTokens: budget)
                guard ticket == current, chat.state.selectedSessionID == owner, query == input else { return }
                result = ChatKnowledgeSearchResult(excerpts: ordered, issues: source.issues)
            } catch is CancellationError {} catch { if ticket == current { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
        }
    }
    private func search() {
        stop(); let current = UUID(), input = query, owner = session.id
        ticket = current; issue = nil; result = nil
        task = Task { @MainActor in
            defer { if ticket == current { task = nil } }
            do {
                let found = try await chat.searchKnowledge(input, sessionID: owner)
                guard ticket == current, chat.state.selectedSessionID == owner else { return }
                result = found
            } catch is CancellationError {} catch {
                if ticket == current { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
            }
        }
    }
}
