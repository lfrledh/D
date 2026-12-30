import AppKit
import DInference
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension ChatWorkbenchView {
    @ViewBuilder func detailContent(_ item: ChatDetail) -> some View {
        switch item {
        case .edit(let edit): editSheet(edit)
        case .message(let owner, let message, let attempt):
            WorkbenchScrollView { messageDetails(message, session: owner, attempt: attempt).workbenchSheetTextPadding() }
                .workbenchSheet(item: $messagePreview, title: label("preview", "预览"), size: .read) { reference in
                    assetPreview(reference)
                }
        case .context(let owner):
            if let session, session.id == owner {
                WorkbenchScrollView { contextPreviewPanel(session).workbenchSheetTextPadding() }
            }
        case .storage(let owner):
            if owner == ObjectIdentifier(chat) {
                WorkbenchScrollView { WorkbenchChatStorageSection(chat: chat).workbenchSheetTextPadding() }
            }
        case .raw(_, let text):
            VStack(alignment: .leading, spacing: 12) {
                Button(clarity("copyRaw"), systemImage: "doc.on.doc") { copy(text) }
                WorkbenchScrollView { Text(text).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }.workbenchSheetTextPadding()

        case .searchHit(let hit):
            VStack(alignment: .leading, spacing: 12) {
                Text(label(hit.textVersion == .selected ? "searchSelectedVersion" : "searchOriginalVersion", "")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                Button(CommonText.copy.text(language), systemImage: "doc.on.doc") { copy(hit.sourceText) }
                WorkbenchScrollView { Text(hit.sourceText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }.workbenchSheetTextPadding()
        case .request(let attempt):
            WorkbenchScrollView { requestInspectionPanel(attempt).workbenchSheetTextPadding() }

        case .projectAttachments(let owner):
            ChatProjectAttachmentSheet(chat: chat, sessionID: owner, resolveSession: {
                    guard let id = try composerOwner(owner, creating: true) else { throw CancellationError() }; return id
                },
                wording: { en, zh in newLabel(en, english: en, chinese: zh) },
                close: { sheets.detail = nil })
        case .knowledgeDirectory(let owner, let url, let inventory, let scoped):
            ChatKnowledgeDirectorySheet(inventory: inventory, wording: { en, zh in newLabel(en, english: en, chinese: zh) },
                importEntries: { entries in
                    guard chat.state.sessions.contains(where: { $0.id == owner }) else { throw DIssue(code: "chat.error.originalSessionClosed") }
                    await importURLs(entries.map(\.url), sessionID: owner, knowledge: true, directoryEntries: entries)
                    if let failure = importFailures[owner]?.first {
                        throw DIssue(failure.raw, code: failure.code ?? "workflow.stepStatus.failed", arguments: failure.arguments)
                    }
                    if let issue = issues[owner] { throw DIssue(issue, code: issueCodes[owner] ?? "workflow.stepStatus.failed", arguments: issueArguments[owner] ?? [:]) }
                }, close: { sheets.detail = nil })
                .onDisappear { if scoped { url.stopAccessingSecurityScopedResource() } }
        case .artifact(let content):
            ChatArtifactEditor(content: content, mermaidDocument: ChatMermaidDocument.document,
                onSave: { value in
                    let saved = try await chat.saveArtifact(value)
                    onAssetsChanged(); return saved
                }, onClose: { sheets.detail = nil })

        case .fields(let choices):
            ChatAnswerFieldSheet(choices: choices, wording: { en, zh in newLabel(en, english: en, chinese: zh) },
                onSave: { field, publication, useInWorkflow in
                    let activity = try chat.beginExternalActivity(); defer { chat.endExternalActivity(activity) }
                    let envelope = try await chat.saveAnswerField(field, assetID: publication, name: workflowText(language, "chat.answerFieldSheet.assetName"), sourceName: workflowText(language, "chat.message.responseAssetName"))
                    try Task.checkCancellation()
                    if chat.isTemporary {
                        guard let source = envelope.fields?["source"]?.assetReferences.first, let onRetainTemporary else { throw DIssue(code: "chat.error.retainUnavailable") }
                        if useInWorkflow, let onSavedValue { try await onSavedValue(envelope, activity) }
                        else { try await onRetainTemporary(source, false, activity) }
                    } else {
                        onAssetsChanged()
                        if useInWorkflow, let onSavedValue { try await onSavedValue(envelope, activity) }
                    }
                }, onClose: { sheets.detail = nil })
        case .citation(let source, let q):
            ChatQuoteSelectionView.NativeTextView(source: source, onSelection: { _ in }, initialRange: q.range)
                .workbenchSheetTextPadding()
        case .quote(let sessionID, let source):
            ChatQuoteSheet(chat: chat, sessionID: sessionID, source: source,
                onSaved: { onAssetsChanged() }, onKeep: { reference, workflow, activity in
                    if chat.isTemporary {
                        guard let onRetainTemporary else { throw DIssue(code: "chat.error.retainUnavailable") }
                        try await onRetainTemporary(reference, workflow, activity)
                    } else {
                        onAssetsChanged()
                        if workflow, let onSavedValue { try await onSavedValue(.asset(reference), activity) }
                    }
                }, onClose: { sheets.detail = nil })
        case .comparison(let sessionID, let attemptID):
            ChatComparisonPanel(chat: chat, sessionID: sessionID, sourceAttemptID: attemptID,
                onClose: { sheets.detail = nil })
        case .presetImport(let presets, let data):
            VStack(alignment: .trailing, spacing: WorkbenchDesign.Space.contentInset) {
                WorkbenchScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        Text(newLabel("importPresetsNote"))
                        ForEach(presets) { item in
                            VStack(alignment: .leading) {
                                Text(item.name).font(.headline)
                                Text(item.prompt).textSelection(.enabled)
                                if let configuration = item.configuration { Text(configuration.operationID).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                            }.padding(.vertical, 6)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(newLabel("importCopies")) {
                    perform(sessionID: chat.state.selectedSessionID) { try chat.importPresets(data); sheets.detail = nil }
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }.workbenchSheetTextPadding()
        case .conversationImport(let data, let title):
            ChatConversationImportSheet(data: data, title: title, containsImport: { id in chat.state.sessions.contains { $0.id == id } },
                onClose: { sheets.detail = nil }, onAccept: { index, chosenTitle, allowingLosses, importID in
                    _ = try await chat.importConversation(data, title: chosenTitle, allowingLosses: allowingLosses,
                                                          importID: importID, selectedConversationIndex: index,
                                                          defaultTitle: workflowText(language, "chat.import.defaultTitle"))
                })
        case .preview(let preview): assetPreview(preview)
        }
    }

    private func assetPreview(_ reference: WorkflowAssetReference) -> some View {
        WorkbenchScrollView {
            QuickAssetPreview(store: chat.store, reference: reference, compact: false).workbenchSheetTextPadding()
        }
    }

    func emptyConversation(width: CGFloat, sidebarShown: Bool) -> some View {
        VStack(spacing: 0) {
            conversationTitle(nil)
            ChatEmptyConversationView(onNew: {
                createSession()
                if chat.state.selectedSessionID != nil { onChooseModel() }
            }).disabled(chat.saveIssue != nil).frame(maxHeight: .infinity)
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .chatMeasured("empty-conversation", probe: layoutProbe)
    }


    var preparationTabs: some View {
        WorkbenchSidebarTabs(title: consistencyText(language, "BAR-LEFT"), selection: $preparationTab, choices: [
                (.settings, consistencyText(language, "TAB-CHAT-LEFT-SETTINGS")),
                (.assets, consistencyText(language, "TAB-CHAT-LEFT-ASSETS")),
                (.tools, consistencyText(language, "TAB-CHAT-LEFT-TOOLS"))], helpPrefix: "TAB-CHAT-LEFT-", measurementScope: "chat-left")
    }
    var configurationPane: some View {
        VStack(spacing: 0) {

            WorkbenchSidebarPages(selection: preparationTab, choices: ChatPreparationTab.allCases, identifier: "chat-left") { tab in
                switch tab {
                case .settings: configurationContent
                case .assets:
                    if let session { materialsContent(session) }
                case .tools:
                    if let session { toolsContent(session) }
                }
            }
        }
    }
    private var configurationContent: some View {
        ScrollViewReader { proxy in
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    if let session, let node = session.configuration,
                       let definition = WorkflowRegistry.standard.operation(node.operationID)?.definition {
                        let identity = node.parameters["modelID"]?.string ?? ""
                        WorkbenchModelCard(definition: definition, modelID: node.parameters["modelID"]?.string,
                            choices: model.projectSession.explicitModelChoices, status: readiness(identity),
                            statusProject: model.projectSession,
                            change: onChooseModel, canChange: chat.isLoaded && session.contextChoices?.deletedAt == nil,
                            changeUnavailableReason: consistencyText(language, !chat.isLoaded ? "help.reason.loading" : "help.reason.deleted"),
                            blockSymbol: "text.bubble")
                            .accessibilityIdentifier("chat-model-picker").chatMeasured("change-model", probe: layoutProbe)
                        WorkbenchModelRecoveryView(identity: identity,
                            project: model.projectSession, onRecover: onRecoverModel)
                            .modifier(ChatContentBlock())
                            .disabled(chat.isRunning || !chat.isLoaded || session.contextChoices?.deletedAt != nil)
                    } else {
                        let title = CommonText.chat.text(language)
                        let change = label("changeModel", "更换模型")
                        Button(action: onChooseModel) {
                            WorkbenchModelBlockLabel(symbol: "text.bubble", title: title) { Text(change) }
                        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                            .disabled(!chat.isLoaded || session?.contextChoices?.deletedAt != nil)
                            .help(change).accessibilityLabel(change).accessibilityIdentifier("chat-model-picker")
                    }
                    if let session {
                        settings(session).id(session.id.uuidString + ":settings")
                    } else {
                        Button(label("new", "新建")) { createSession() }.disabled(!chat.isLoaded || chat.saveIssue != nil)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.onChange(of: organizationRequest) { _, _ in proxy.scrollTo("conversation-organization", anchor: .top) }
                .onChange(of: limitFocusRequest, initial: true) { _, request in
                    if request != nil, let owner = limitFocusSessionID, session?.id == owner,
                       let node = session?.configuration {
                        proxy.scrollTo(node.outputBudgetKey + "-" + owner.uuidString, anchor: .center)
                    }
                }
        }
    }

    private func materialsContent(_ session: ChatSession) -> some View {
        VStack(spacing: WorkbenchDesign.Space.block) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.historyInset) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        HStack {
                            Text(workflowText(language, "close04.chat.attachments")).fontWeight(.semibold)
                            Spacer(minLength: 0)
                            attachmentMenu(session, sidebar: true)
                        }.padding(.leading, WorkbenchDesign.Space.block)
                        if !session.attachments.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(session.attachments) { item in
                                    if item.id != session.attachments.first?.id { WorkbenchDivider() }
                                    attachmentRow(item, removable: true, sessionID: session.id)
                                        .padding(.horizontal, WorkbenchDesign.Space.contentInset)
                                }
                            }.modifier(ChatContentBlock())
                        }
                    }
                    ChatKnowledgePanel(chat: chat, session: session, quote: { id in
                        perform(sessionID: session.id) { present(.quote(session.id, try chat.quoteSource(kind: .document, id: id, sessionID: session.id))) }
                    },
                        importDocuments: { Task { await chooseAttachments(for: session.id, knowledge: true) } },
                        importDirectory: { Task { await chooseKnowledgeDirectory(for: session.id) } },
                        preview: { present(.preview($0)) },
                        wording: { english, chinese in
                            language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english
                        }).id(session.id.uuidString + ":knowledge")
                }
            }
            WorkbenchActionRow(workflowText(language, "close04.chat.review"), icon: "eye") {
                present(.context(session.id))
            }.modifier(ChatContentBlock())
                .accessibilityIdentifier("chat-context-preview-toggle")
        }
    }

    private func toolsContent(_ session: ChatSession) -> some View {
        WorkbenchScrollView {
            ChatToolsPanel(chat: chat, session: session,
                chooseSearchCredential: { _ in openSettings?("network") },
                openArtifact: { present(.artifact($0)) },
                wording: { en, zh in newLabel(en, english: en, chinese: zh) })
                .id(session.id.uuidString + ":tools")
                .padding(WorkbenchDesign.Space.block).modifier(ChatContentBlock())
        }
    }

    private var conversationBrowser: some View {
        let sessions = chat.state.sessions, selected = chat.state.selectedSessionID
        return ChatSessionBrowser(projection: .init(owner: ObjectIdentifier(chat), sessions: sessions,
            selected: selected, query: search, archived: showArchived, deleted: showDeleted,
            favorites: favoritesOnly, tag: selectedTag, language: language?.effectiveLanguageIdentifier ?? "",
            filePanelBusy: filePanelBusy, isLoaded: chat.isLoaded, hasSaveIssue: chat.saveIssue != nil)) {
                sidebarContent(sessions, selected: selected, filePanelBusy: filePanelBusy)
            }.equatable()
    }

    private func sidebarContent(_ sessions: [ChatSession], selected: UUID?, filePanelBusy: Bool) -> some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let filter = workflowText(language, "baseline02.library.filters")
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Image(systemName: "magnifyingglass").font(.system(size: WorkbenchDesign.Icon.tool)).accessibilityHidden(true)
                    TextField(newLabel("lexicalSearch"), text: $search)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("chat-history-search")
                        .help(label("searchHelp", "")).disabled(showDeleted)
                }
                .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.trailing, WorkbenchDesign.Space.contentInset)
                .frame(minHeight: WorkbenchDesign.Height.composerControl)
                .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("glass-chat-search")
                .workbenchMeasureLayout("glass-chat-search")
                .chatMeasured("glass-chat-search", probe: layoutProbe)
                WorkbenchMenu(filter) {
                    WorkbenchMenuRows(items: [
                        .init(id: "favorites", title: newLabel("favoritesOnly"), checked: favoritesOnly,
                            action: { favoritesOnly.toggle() }),
                        .init(id: "tags", title: newLabel("tagFilterAccessibility"), children:
                            ([""] + allTags(sessions)).map { tag in
                                .init(id: "tag:" + tag, title: tag.isEmpty ? newLabel("allTags") : tag,
                                    checked: selectedTag == tag, action: { selectedTag = tag })
                            }),
                        .init(id: "separator-archived", title: "", separator: true),
                        .init(id: "archived", title: label("archived", "已归档"), checked: showArchived,
                            action: { showArchived.toggle() }),
                        .init(id: "deleted", title: newLabel("deleted"), checked: showDeleted,
                            action: { showDeleted.toggle() })
                    ])
                } label: {
                    Image(systemName: "line.3.horizontal.decrease").font(.system(size: WorkbenchDesign.Icon.tool))
                }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.composerControl, fill: WorkbenchDesign.Ink.block))
                    .help(filter).accessibilityLabel(filter).accessibilityIdentifier("chat-history-filter")
                    .workbenchMeasureLayout("glass-chat-filter")
                    .chatMeasured("glass-chat-filter", probe: layoutProbe)
            }
            .onChange(of: showDeleted) { _, _ in selectedTag = "" }
            WorkbenchScrollView {
                LazyVStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    if !search.isEmpty && !showDeleted {
                        Text(newLabel("lexicalResults"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        let hits = searchHits(sessions)
                        let titles = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.title) })
                        ForEach(hits.indices, id: \.self) { index in
                            let hit = hits[index]
                            Button {
                                do {
                                    if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
                                    searchJump = try ChatContextCommands.open(hit, in: chat)
                                    closeNarrowPanel()
                                    if hit.textVersion != nil { present(.searchHit(hit)) }
                                } catch {
                                    report(error.localizedDescription, for: hit.sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(titles[hit.sessionID] ?? "")
                                        .workbenchSheetFont(WorkbenchDesign.Font.caption).bold().lineLimit(1).help(titles[hit.sessionID] ?? "")
                                    Text(searchExcerpt(hit)).lineLimit(2).help(searchExcerpt(hit))
                                    if let version = hit.textVersion {
                                        Text(label(version == .selected ? "searchSelectedVersion" : "searchOriginalVersion", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, WorkbenchDesign.Space.block).padding(.horizontal, WorkbenchDesign.Space.contentInset)
                            }.buttonStyle(ChatRowButtonStyle())
                                .accessibilityLabel(newLabel("searchResult") + searchExcerpt(hit))
                                .accessibilityIdentifier("chat-search-hit-\(hit.sessionID.uuidString)-\(hit.messageID?.uuidString ?? "title")-\(index)")
                        }
                    } else {
                        ForEach(visibleSessions(sessions)) { item in
                            sessionRow(item, selected: selected == item.id)
                        }
                    }
                }
            }
        }
    }

    private func sessionRow(_ item: ChatSession, selected: Bool) -> some View {
        let actions = newLabel("sessionActionsShort")
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let context = "session:\(item.id):\(item.selectedLeafID?.uuidString ?? "none"):\(item.archived):\(String(describing: item.contextChoices))"
        func selectRow(closePanel: Bool) {
            do {
                if chat.state.selectedSessionID != item.id {
                    if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
                    searchJump = nil
                    try chat.selectSession(item.id)
                }
                if closePanel { closeNarrowPanel() }
            } catch {
                report(error.localizedDescription, for: item.id, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
            }
        }
        return HStack(spacing: WorkbenchDesign.Space.block) {
            Button { selectRow(closePanel: true) } label: {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                        if item.contextChoices?.pinned == true {
                            Image(systemName: "pin.fill").font(.system(size: WorkbenchDesign.Icon.chevron))
                        }
                        Text(item.title).font(.system(size: CGFloat(model.chatDisplaySettings.preferences.textPointSize), weight: selected ? .semibold : .regular))
                            .lineLimit(1).help(item.title)
                        if ownsGeneration(item.id) {
                            ProgressView().controlSize(.mini)
                                .accessibilityLabel(workflowText(language, "chat.list.generating"))
                                .accessibilityIdentifier("chat-list-generating")
                        }
                    }
                    Text(item.isUnreadable ? workflowText(language, "chat.repair.pageBadge") : "\(item.messages.count) " + label("messages", "条消息"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).monospacedDigit().foregroundStyle(.workbenchDetail)
                    if let tags = item.contextChoices?.tags, !tags.isEmpty {
                        Text(tags.joined(separator: " · ")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                            .foregroundStyle(.workbenchDetail).lineLimit(1).help(tags.joined(separator: " · "))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, WorkbenchDesign.Space.block).padding(.leading, WorkbenchDesign.Space.contentInset)
            }.buttonStyle(ChatRowButtonStyle()).help(([item.title] + (item.contextChoices?.tags ?? [])).joined(separator: " · "))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("chat-session-select-\(item.id.uuidString)")
            WorkbenchMenu(actions) {
                WorkbenchMenuRows(items: sessionMenuItems(item).map(ChatActionMenu.convert))
            } label: {
                Image(systemName: "ellipsis").font(.system(size: WorkbenchDesign.Icon.compactAction))
            }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.messageAction))
                .help(actions).accessibilityLabel(actions)
                .accessibilityIdentifier("chat-session-actions-" + item.id.uuidString)
                .modifier(ChatMenuScope(contextID: context))
        }.padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
            .background(palette.ink(selected ? WorkbenchDesign.Ink.listSelected : 0),
                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
            .workbenchContextMenu(shape: .block, beforeOpen: { selectRow(closePanel: false) }) {
                if chat.state.selectedSessionID == item.id {
                    WorkbenchMenuRows(items: sessionMenuItems(item).map(ChatActionMenu.convert))
                }
            }
            .environment(\.workbenchMenuContext, "session:\(ObjectIdentifier(chat.store)):" + context)
    }

    private func searchExcerpt(_ hit: ChatSearchHit) -> String {
        guard let range = Range(hit.range, in: hit.sourceText) else { return String(hit.sourceText.prefix(80)) }
        let start = hit.sourceText.index(range.lowerBound, offsetBy: -35, limitedBy: hit.sourceText.startIndex) ?? hit.sourceText.startIndex
        let end = hit.sourceText.index(range.upperBound, offsetBy: 45, limitedBy: hit.sourceText.endIndex) ?? hit.sourceText.endIndex
        return String(hit.sourceText[start..<end]).replacingOccurrences(of: "\n", with: " ")
    }

    func conversationTitle(_ session: ChatSession?, leaves: [ChatMessage] = []) -> some View {
        let new = CommonText.newConversation.text(language)
        let paths = label("paths", "路径")
        return ChatTitleCapsule(title: session?.title ?? CommonText.chat.text(language)) {
            if chat.isTemporary {
                let notice = workflowText(language, "refinement.chat.temporaryNotice")
                let shortNotice = workflowText(language, "close04.chat.cacheNotice")
                let initialTitle = session?.id == chat.state.sessions.first?.id &&
                    session?.messages.isEmpty == true && session?.contextChoices?.manuallyNamed != true
                Text(initialTitle ? shortNotice : notice).help(notice)
            } else if session?.contextChoices?.deletedAt != nil {
                Text(newLabel("deletedReadOnly")).help(newLabel("deletedReadOnly"))
            } else if session?.archived == true {
                Text(newLabel("archivedReadOnly")).help(newLabel("archivedReadOnly"))
            } else if let node = session?.configuration,
                      let id = node.parameters["modelID"]?.string, !id.isEmpty {
                let name = WorkbenchModelCard.chatModelName(operationID: node.operationID, modelID: id,
                    choices: model.projectSession.explicitModelChoices, language: language)
                WorkbenchModelStatusText(identity: id, project: model.projectSession, fallback: readiness(id),
                    prefix: name + " · ").help(name + " · " + readiness(id))
            } else {
                let status = workflowText(language, "chat.noModel")
                Text(status).help(status)
            }
        } actions: {
            if let session, !session.messages.isEmpty {
                WorkbenchMenu(paths) {
                    WorkbenchMenuRows(items: leaves.map { leaf in
                        .init(id: leaf.id.uuidString, title: branchSummary(leaf), checked: leaf.id == session.selectedLeafID,
                            action: { perform(sessionID: session.id) { try chat.selectLeaf(leaf.id, sessionID: session.id) } })
                    })
                } label: {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: WorkbenchDesign.Icon.action))
                }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                    .help(paths).accessibilityLabel(paths).accessibilityIdentifier("chat-paths")
                    .modifier(ChatMenuScope(contextID: "path:\(session.id):\(session.selectedLeafID?.uuidString ?? "none")"))
                    .chatMeasured("paths", probe: layoutProbe)
            }
            Button(action: createSession) {
                Image(systemName: "square.and.pencil").font(.system(size: WorkbenchDesign.Icon.action))
            }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                .disabled(!chat.isLoaded || chat.saveIssue != nil)
                .help(new).accessibilityLabel(new).accessibilityIdentifier("chat-new-conversation")
            textWorkspaceActions(chatCommands.importConversation)
        }.chatMeasured("topbar", probe: layoutProbe)
    }

    struct ChatSourceSelection: Equatable {
        let owner: ObjectIdentifier
        let sessionID: UUID
        let messageID: UUID
        let attemptID: UUID?
    }
    private struct ChatSourceProjection {
        let message: ChatMessage
        let attempt: ChatAttempt?
        let question: ChatMessage?
    }
    private func sourceSelection(for session: ChatSession) -> ChatSourceSelection? {
        if let explicit = sourceSelections[session.id] { return explicit }
        let selected = inspectedAttemptID.flatMap { id in session.attempts.first { $0.id == id } }
        let message = selected.flatMap { attempt in session.messages.first { $0.id == attempt.assistantMessageID } }
            ?? (try? session.path(to: session.selectedLeafID))?.last(where: { $0.role == .assistant })
        guard let message else { return nil }
        return .init(owner: ObjectIdentifier(chat), sessionID: session.id, messageID: message.id, attemptID: message.attemptID)
    }
    private func sourceProjection(_ selection: ChatSourceSelection, in session: ChatSession) -> ChatSourceProjection? {
        guard selection.owner == ObjectIdentifier(chat), selection.sessionID == session.id,
              let message = session.messages.first(where: { $0.id == selection.messageID && $0.role == .assistant }),
              message.attemptID == selection.attemptID else { return nil }
        guard let attemptID = selection.attemptID else { return .init(message: message, attempt: nil, question: nil) }
        guard let attempt = session.attempts.first(where: { $0.id == attemptID && $0.sessionID == session.id && $0.assistantMessageID == message.id }),
              let question = session.messages.first(where: { $0.id == attempt.userMessageID && $0.role == .user }) else { return nil }
        return .init(message: message, attempt: attempt, question: question)
    }
    func openSources(messageID: UUID, sessionID: UUID, attemptID: UUID?) {
        guard chat.state.selectedSessionID == sessionID, let current = chat.selectedSession else { return }
        let selection = ChatSourceSelection(owner: ObjectIdentifier(chat), sessionID: sessionID, messageID: messageID, attemptID: attemptID)
        guard sourceProjection(selection, in: current) != nil else { return }
        sourceSelections[sessionID] = selection; inspectorTab = .sources; showInspector = true
    }
    @ViewBuilder private func sourcesContent(_ session: ChatSession) -> some View {
        if let selection = sourceSelection(for: session), let value = sourceProjection(selection, in: session) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(newLabel("answerSources")).font(.headline)
                    if let attempt = value.attempt, let question = value.question {
                        Text(attempt.createdAt, style: .date).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        Text(newLabel("questionMaterials")).font(.subheadline)
                        ForEach(question.attachments.filter { $0.sourceOnly != true }) { item in attachmentRow(item, removable: false, sessionID: session.id) }
                        if question.attachments.contains(where: { $0.sourceOnly == true }) {
                            Text(newLabel("recordedOriginals")).font(.subheadline)
                            Text(newLabel("originalsNote")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            ForEach(question.attachments.filter { $0.sourceOnly == true }) { item in attachmentRow(item, removable: false, sessionID: session.id) }
                        }
                        ForEach(question.knowledgeExcerpts ?? []) { excerpt in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(excerpt.name).font(.subheadline)
                                Text(excerpt.text).textSelection(.enabled)
                                Button(workflowText(language, "chat.quote.locate")) {
                                    perform(sessionID: session.id) {
                                        guard let now = chat.selectedSession, now.id == session.id,
                                              sourceProjection(selection, in: now)?.question?.knowledgeExcerpts?.contains(excerpt) == true,
                                              let doc = chat.state.knowledgeDocuments?.first(where: {
                                                  $0.material.reference == excerpt.source
                                              }) else { throw DIssue(code: "chat.error.quoteKnowledgeChanged") }
                                        let src = try chat.quoteSource(kind: .document, id: doc.id, sessionID: session.id)
                                        let q = try ChatQuoteSelection(source: src, range: NSRange(
                                            location: excerpt.utf16Offset, length: excerpt.utf16Length))
                                        guard q.text.utf8.elementsEqual(excerpt.text.utf8) else {
                                            throw DIssue(code: "chat.error.quoteKnowledgeChanged")
                                        }
                                        present(.citation(src, q))
                                    }
                                }
                                Button(newLabel("sourceOriginal")) { present(.preview(excerpt.source)) }
                            }
                        }
                        if question.attachments.isEmpty, (question.knowledgeExcerpts ?? []).isEmpty {
                            Text(newLabel("noQuestionMaterials")).foregroundStyle(.workbenchDetail)
                        }
                        Text(newLabel("sourceHistoryNote")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        Button(newLabel("inspectRequest")) {
                            guard let current = chat.selectedSession, let recorded = sourceProjection(selection, in: current)?.attempt else { return }
                            present(.request(recorded))
                        }
                    } else {
                        Text(newLabel("importedSourcesUnavailable")).foregroundStyle(.workbenchDetail)
                    }
                }.padding(WorkbenchDesign.Space.contentInset).modifier(ChatContentBlock())
            }
        } else {
            ContentUnavailableView(newLabel("noSourceSelection"), systemImage: "text.book.closed",
                description: Text(newLabel("chooseAnswerSources")))
        }
    }

    var inspectorTitle: String {
        switch inspectorTab {
        case .conversations: CommonText.conversations.text(language)
        case .artifacts: CommonText.results.text(language)
        case .sources: CommonText.sources.text(language)
        }
    }

    var inspectorTabs: some View {
        WorkbenchSidebarTabs(title: consistencyText(language, "BAR-RIGHT"), selection: $inspectorTab, choices: [
                (.conversations, CommonText.conversations.text(language)),
                (.artifacts, CommonText.results.text(language)),
                (.sources, CommonText.sources.text(language))], helpPrefix: "TAB-CHAT-RIGHT-", measurementScope: "chat-right")
    }

    var inspector: some View {
        VStack(spacing: 0) {
            WorkbenchSidebarPages(selection: inspectorTab, choices: ChatInspectorTab.allCases, identifier: "chat-right") { tab in
                switch tab {
                case .conversations:
                    conversationBrowser.environment(\.workbenchLayoutObservation, layoutObservation)
                case .artifacts, .sources:
                    if let session {
                        if tab == .artifacts {
                            artifactsContent(session).id(session.id)
                        } else {
                            sourcesContent(session).id(session.id)
                        }
                    } else {
                        Text(label("noConversation", "尚未选择对话")).foregroundStyle(.workbenchDetail).padding()
                    }
                }
            }
        }.accessibilityIdentifier("chat-inspector")
    }
    private func artifactsContent(_ session: ChatSession) -> some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                Text(newLabel("savedAnswers")).font(.headline)
                Button(newLabel("newArtifact")) {
                    present(.artifact(.init(sessionID: session.id, title: newLabel("untitledArtifact"), kind: .markdown, text: "")))
                }
                ForEach(session.artifacts ?? [], id: \.output) { value in
                    let displayTitle = workflowText(language, "chat.artifact.versionTitle", arguments: ["title": value.title, "version": String(value.revision)])
                    HStack {
                        Button(displayTitle) { present(.artifact(value)) }
                        if let output = value.output {
                            Button(CommonText.useResultInWorkflow.text(language)) { onSavedAsset(output) }
                        }
                    }
                }
                ForEach(session.attempts.filter { $0.output != nil }) { attempt in
                    if let output = attempt.output {
                        Button(label("preview", "预览") + " · " +
                               String(attempt.answerBody.prefix(36))) {
                            present(.preview(output))
                        }
                    }
                }
                if !session.attempts.contains(where: { $0.output != nil }) {
                    Text(newLabel("noArtifacts")).foregroundStyle(.workbenchDetail)
                }
            }.padding(WorkbenchDesign.Space.contentInset).modifier(ChatContentBlock())
        }
    }

    @ViewBuilder func contextPreviewPanel(_ session: ChatSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showContextPreview {
                Text(newLabel("contextPreviewTitle")).font(.subheadline.bold())
            }
            Text(newLabel("contextPreviewNote"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if chat.hasPendingAutomaticSearch(for: session) {
                Text(label("pendingSearchNote", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            let result = Result { try chat.contextPreview(sessionID: session.id) }
            let summaries = (try? result.get().summaryUses) ?? []
            ForEach(chat.selectedPath) { message in
                let status = ChatContextRowStatus.forMessage(message, in: session, summaryUses: summaries)
                let summary = newLabel("contextRow.\(status.rawValue)") + " · " + branchSummary(message)
                Text(summary).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(2).help(summary)
                    .chatMeasured("context-row-\(message.id.uuidString)", probe: layoutProbe)
                    .accessibilityIdentifier("chat-context-row-\(message.id.uuidString)")
            }
            switch result {
            case .success(let plan):
                Text(workflowText(language, "chat.estimatedInput", arguments: ["count": String(plan.estimatedTokens)]))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
                    .help(label("inputEstimateHelp", ""))
                if let limit = session.configuration?.parameters["maximumPromptTokens"]?.integer {
                    Text(workflowText(language, "chat.inputLimit", arguments: ["count": String(limit)]))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption)
                    if plan.estimatedTokens > limit {
                        Text(newLabel("overEstimate"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
                        Text(label("inputEstimateHelp", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                }
                Text(newLabel("contextMedia") + String(plan.images.count) +
                     newLabel("contextVideos") + String(plan.videos.count))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
            case .failure(let error):
                WorkbenchIssueText(raw: error.localizedDescription, key: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                    .accessibilityIdentifier("chat-context-preview-error")
            }
        }.accessibilityIdentifier("chat-context-preview")
            .chatMeasured("context-preview-\(session.id.uuidString)", probe: layoutProbe)
    }

    func requestInspectionPanel(_ attempt: ChatAttempt) -> some View {
        let snapshot = ChatRequestInspection(attempt: attempt)
        return VStack(alignment: .leading, spacing: 8) {
            Text(newLabel("frozenRequest"))
                .font(.subheadline.bold())
            Text(newLabel("frozenRequestNote"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            ForEach(snapshot.sections.filter { ["input", "messages"].contains($0.id) }) { section in
                VStack(alignment: .leading, spacing: 8) {
                    Text(requestSectionTitle(section)).font(.subheadline.bold())
                    requestFields(section, attempt: attempt)
                }
            }
            ForEach(snapshot.sections.filter { !["input", "messages"].contains($0.id) }) { section in
                DisclosureGroup(requestSectionTitle(section)) {
                    requestFields(section, attempt: attempt)
                }.chatMeasured("request-section-" + section.id + "-" + attempt.id.uuidString, probe: layoutProbe)
            }
            Button(newLabel("copyRedactedJSON")) {
                copy(snapshot.redactedJSON)
            }.accessibilityIdentifier("chat-copy-request-json")
            ChatRunFeedbackView(chat: chat, attempt: attempt).id(attempt.id)
            DisclosureGroup(newLabel("rawDetails")) {
                Text(snapshot.redactedJSON).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                    .accessibilityIdentifier("chat-request-json")
            }
        }.accessibilityIdentifier("chat-request-inspection")
            .chatMeasured("request-inspection-\(attempt.id.uuidString)", probe: layoutProbe)
    }

    private func requestSectionTitle(_ section: ChatRequestInspection.Section) -> String {
        workflowText(language, "chat.requestSection.\(section.id)", fallback: section.title)
    }
    @ViewBuilder func requestFields(_ section: ChatRequestInspection.Section, attempt: ChatAttempt) -> some View {
        if section.id == "input" {
            ForEach(section.fields.filter { ["system", "format"].contains($0.id) }) { field in
                requestField(field, section: section.id, attempt: attempt.id)
            }
            DisclosureGroup(newLabel("inputTechnicalDetails")) {
                ForEach(section.fields.filter { !["system", "format"].contains($0.id) }) { field in
                    requestField(field, section: section.id, attempt: attempt.id)
                }
            }
        } else {
            ForEach(section.fields) { field in requestField(field, section: section.id, attempt: attempt.id) }
        }
    }
    private func requestField(_ field: ChatRequestInspection.Field, section: String, attempt: UUID) -> some View {
        let title = field.labelText.map { requestDisplayText($0) }
            ?? workflowText(language, "chat.requestField.\(section).\(field.id)", fallback: field.label)
        let value = field.valueParts.map { requestDisplayText($0) }.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            Text(value.isEmpty ? newLabel("notSpecified") : value)
                .workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
        }.chatMeasured("request-field-\(section)-\(field.id)-\(attempt.uuidString)", probe: layoutProbe)
    }

    private func requestDisplayText(_ text: ChatRequestInspection.DisplayText) -> String {
        guard let key = text.key else { return text.source }
        return workflowText(language, key, fallback: text.source, arguments: text.arguments)
    }
}
