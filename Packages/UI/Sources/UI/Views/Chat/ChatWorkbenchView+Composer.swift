import AppKit
import DInference
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension ChatWorkbenchView {
    static let storageLimitCode = "project.failure.chatRecordSizeLimit"
    var storageBlocked: Bool {
        chat.state.storageLimitBytes != nil &&
            (chat.storageLimitRequiresDecision || chat.saveIssueCode == Self.storageLimitCode)
    }
    private func isStorageDecision(_ code: String?) -> Bool {
        code == Self.storageLimitCode && storageBlocked
    }

    @ViewBuilder private var storageNotice: some View {
        if let snapshot = storageSnapshot,
           storageBlocked || fullStorage == snapshot {
            let limit = ByteCountFormatStyle(style: .file, spellsOutZero: false,
                locale: Locale(identifier: language?.effectiveLanguageIdentifier ?? "zh-Hans")).format(Int64(snapshot.limit))
            let notice = workflowText(language, "close04.chat.limitReached", arguments: ["limit": limit])
            ViewThatFits(in: .horizontal) {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Text(notice).fixedSize()
                    Spacer(minLength: 0)
                    storageActions.fixedSize()
                }
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                    storageActions
                }
            }
            .workbenchSheetFont(WorkbenchDesign.Font.caption)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-storage-limit")
        }
    }

    private var storageActions: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            Button(workflowText(language, "close04.chat.raiseLimit")) { present(.storage(ObjectIdentifier(chat))) }
                .accessibilityIdentifier("chat-storage-raise")
            Button(workflowText(language, "close04.chat.manage")) {
                inspectorTab = .conversations
                showInspector = true
            }.accessibilityIdentifier("chat-storage-manage")
        }
    }

    func closedComposer(_ session: ChatSession) -> some View {
        let deleted = session.contextChoices?.deletedAt != nil
        return VStack(alignment: .leading, spacing: 10) {
            Text(deleted
                ? newLabel("composerDeleted")
                : newLabel("composerArchived"))
            if !session.draft.isEmpty {
                DisclosureGroup(newLabel("preservedDraft")) {
                    Text(session.draft).textSelection(.enabled).lineLimit(6)
                }
            }
            HStack {
                Button(newLabel("restoreForInput")) {
                    perform(sessionID: session.id) {
                        if deleted { try chat.setDeleted(false, sessionID: session.id) }
                        else { try chat.setArchived(false, sessionID: session.id) }
                    }
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).accessibilityIdentifier("chat-composer-restore")
                Button(CommonText.newConversation.text(language)) { createSession() }
                    .accessibilityIdentifier("chat-composer-new")
            }.disabled(!chat.isLoaded || chat.saveIssue != nil || chat.activeSessionID == session.id)
            if chat.canStopGeneration { composerSubmitButton(session) }
            if chat.isAssisting {
                Button(newLabel("stopAssistance")) {
                    Task { await chat.cancelAssistance() }
                }
            }
            importFailureText(for: session.id)
            if let issue = issues[session.id], !isStorageDecision(issueCodes[session.id]) {
                WorkbenchIssueText(raw: issue, key: issueCodes[session.id], arguments: issueArguments[session.id] ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
            }
            storageNotice
            if let issue = chat.saveIssue, !isStorageDecision(chat.saveIssueCode) {
                Text(label("projectSaveIssue", "项目聊天保存失败：") + ChatErrorText.display(issue, code: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:], language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
            }
            if chat.pendingSaveAttemptID != nil || chat.saveIssue != nil {
                Button(CommonText.retrySaving.text(language)) { Task { await chat.retrySave() } }
                    .help(clarity("retrySaveHelp"))
                    .disabled(chat.isRunning).accessibilityIdentifier("chat-composer-retry-save")
                    .chatMeasured("composer-retry-save", probe: layoutProbe)
                recoveryButton(session.id)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .workbenchPanel(cornerRadius: 20).padding(.horizontal, 8).padding(.top, 8)
            .accessibilityIdentifier("chat-composer-readonly")
    }

    func composer(_ session: ChatSession, availableHeight: CGFloat) -> some View {
        let font = NSFont.systemFont(ofSize: CGFloat(model.chatDisplaySettings.preferences.textPointSize))
        let heightLimit = speechExpanded ? min(100, max(52, availableHeight * 0.16)) : max(52, availableHeight * 0.3)
        let singleLineHeight = chatEditorLineHeight(lines: 1, font: font)
        // Keep complete lines at the viewport boundaries. NativeTextEditor
        // owns scrolling, including the inset above and below the last line.
        let editorLimit = composerHeightLimit(heightLimit, font: font, singleLine: singleLineHeight)
        let speechLimit = min(180, max(72, availableHeight * 0.24))
        let hardBreak = session.draft.contains("\n")
        let shape = ChatComposerShape(multiline: !session.attachments.isEmpty || composerUsesTwoRows || hardBreak)
        let extensionShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        return VStack(alignment: .leading, spacing: 8) {
            if let onImagePrompt, let suggestion, suggestion.source.session == session.id,
               suggestionSource == suggestion.source, !dismissedSuggestions.contains(session.id) {
                HStack {
                    Button {
                        guard composerIsCurrent(session.id), suggestionSource == suggestion.source else { return }
                        onImagePrompt(suggestion.prompt, nil)
                    } label: { Text(workflowText(language, "chat.start.imageHint")) }.buttonStyle(.link)
                    Spacer()
                    Button { dismissedSuggestions.insert(session.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .accessibilityLabel(workflowText(language, "workflow.preview.close"))
                }.padding(.horizontal, 12)
            }
            if chat.isAssisting {
                HStack {
                    Text(newLabel("assistanceRunning")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    Spacer()
                    Button(newLabel("stopAssistance")) { Task { await chat.cancelAssistance() } }
                }
            }
            RetainedContentHost(content:
                WorkbenchScrollView {
                    ChatSpeechPanel(chat: chat, project: model.projectSession, sessionID: session.id,
                        onImportAudio: { locale in Task { await chooseTranscriptionFile(sessionID: session.id, locale: locale) } },
                        onOpenSettings: openSettings.map { open in { open("voice") } })
                        .padding(8)
                }.environment(\.dLanguageStore, language)
                    .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
                    .preferredColorScheme(colorScheme)
                    .foregroundStyle(palette.foregroundColor, palette.secondaryColor)
                    .tint(palette.accentColor).disabled(!speechExpanded),
                visible: speechExpanded, identifier: "chat-speech-host")
                .id(session.id.uuidString + ":speech")
                .transaction { $0.animation = nil }
                .frame(height: speechExpanded ? speechLimit : 0).clipped()
                .allowsHitTesting(speechExpanded)
                .accessibilityHidden(!speechExpanded)
                .clipShape(extensionShape)
                .background {
                    if speechExpanded { Color.clear.workbenchPanel(in: extensionShape) }
                }
                .workbenchMotion(value: speechExpanded)
            if chat.pendingSaveAttemptID != nil || chat.saveIssue != nil {
                HStack(spacing: WorkbenchDesign.Space.block) {
                        Button(CommonText.retrySaving.text(language)) { Task { await chat.retrySave() } }
                            .help(clarity("retrySaveHelp"))
                            .disabled(chat.isRunning)
                        recoveryButton(session.id)
                }
            }
            importFailureText(for: session.id)
            if let issue = issues[session.id], !isStorageDecision(issueCodes[session.id]) {
                WorkbenchIssueText(raw: issue, key: issueCodes[session.id], arguments: issueArguments[session.id] ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if let saveIssue = chat.saveIssue, saveIssue != issues[session.id], !isStorageDecision(chat.saveIssueCode) {
                Text(label("projectSaveIssue", "项目聊天保存失败：") + ChatErrorText.display(saveIssue, code: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:], language: language))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if let globalIssue, !isStorageDecision(globalIssueCode) {
                WorkbenchIssueText(raw: globalIssue, key: globalIssueCode, arguments: globalIssueArguments).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if chat.selectedPath.last?.role == .user {
                Text(label("awaitingReply", "所选路径止于用户消息；请点“生成回复”，或选已完成路径。"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            storageNotice
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
                if !session.attachments.isEmpty {
                    WorkbenchHorizontalStrip(height: attachmentHeight) {
                        ForEach(session.attachments) { item in
                            attachmentChip(item, sessionID: session.id)
                        }
                    }
                    .accessibilityIdentifier("chat-attachment-strip")
                }
                ChatComposerLayout(singleLine: singleLineHeight, hardBreak: hardBreak) {
                    attachmentMenu(session, sidebar: false)
                    NativeTextEditor(value: session.draft, editEpoch: 0,
                        isEditable: !session.archived && session.contextChoices?.deletedAt == nil && chat.canEditDraft(session.id),
                        accessibilityIdentifier: "chat-draft-\(session.id.uuidString)",
                        accessibilityLabel: newLabel("messageDraft"),
                        onEdit: { value in editComposer(value, captured: session.id) },
                        pointSize: CGFloat(model.chatDisplaySettings.preferences.textPointSize),
                        sendsOnReturn: model.chatDisplaySettings.preferences.sendShortcut == .return,
                        onSubmit: { submitFromComposer(session.id) },
                        onFileDrop: { urls in
                            let owner = session.id
                            Task { await importURLs(urls, sessionID: owner) }
                        }, onImagePromise: { receiveComposerImages($0, owner: session.id) },
                        onFileHover: { composerFileTargeted = $0 }, onWebLinkHover: { composerLink = $0 }, onCanvasDrop: { items in
                            let owner = session.id
                            Task { await importSharedAssets(items, sessionID: owner) }
                        }, contentHeight: singleLineHeight...editorLimit, transparentBackground: true,
                        foregroundColor: NSColor(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor),
                        placeholder: chat.canStopGeneration && !ownsGeneration(session.id)
                            ? workflowText(language, "chat.otherRunning.placeholder") : chat.saveIssue == nil
                            ? !Self.hasModel(session) ? workflowText(language, "chat.start.first") : refinement("draftPlaceholder", "Write a message, or drop files here…", "输入消息，或拖入文件…")
                            : newLabel("draftSaveBlocked"),
                        focusRequest: composerFocusRequest,
                        liveValue: Binding(get: {
                            guard let id = try? composerOwner(session.id, creating: false),
                                  let current = chat.state.sessions.first(where: { $0.id == id }) else { return session.draft }
                            return current.draft
                        }, set: { editComposer($0, captured: session.id) }))
                        .id(session.id.uuidString + ":draft")
                        .fixedSize(horizontal: false, vertical: true)
                        .chatMeasured("composer-editor", probe: layoutProbe)
                        .help(composerShortcutHint)
                        .frame(minHeight: WorkbenchDesign.Height.composerControl)
                    HStack(spacing: WorkbenchDesign.Space.compactInset) {
                        thinkingMenu(session)
                        composerSpeechButton
                    }
                    HStack(spacing: 0) { composerSubmitButton(session) }
                }
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: Bool.self) {
                    $0.size.height > max(singleLineHeight, WorkbenchDesign.Height.composerControl) + 1
                } action: { composerUsesTwoRows = $0 }
            }
            .padding(WorkbenchDesign.Space.block)
            .background {
                Color.clear.contentShape(shape).onTapGesture { composerFocusRequest = UUID() }
                    .accessibilityHidden(true)
            }
            .background {
                Color.clear.workbenchPanel(in: shape)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("glass-chat-composer")
                    .allowsHitTesting(false)
            }
            .overlay {
                if composerFileTargeted || composerAssetTargeted {
                    shape.strokeBorder(palette.accentColor, lineWidth: WorkbenchDesign.Stroke.dropTarget)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .workbenchMeasureLayout("glass-chat-composer")
            .chatMeasured("composer-capsule", probe: layoutProbe)
            .workbenchMotion(value: chat.canStopGeneration)
        }
        .workbenchMotion(value: session.attachments.map(\.id))
        .frame(maxWidth: .infinity)
        .padding(.horizontal, WorkbenchDesign.Space.composerSide).padding(.top, WorkbenchDesign.Space.block)
        .background {
            QuickFilePromiseDrop(enabled: workspaceVisible && !session.archived && session.contextChoices?.deletedAt == nil && chat.saveIssue == nil,
                hover: { _ in composerAssetTargeted = true; return true }, leave: { composerAssetTargeted = false },
                receive: { reads, _ in receiveComposerImages(.success(reads), owner: session.id) },
                failure: { _ = receiveComposerImages(.failure($0), owner: session.id) })
        }
        .mediaDrop(isTargeted: $composerAssetTargeted, editorLink: composerLink) { providers, _ in
            guard workspaceVisible, !providers.isEmpty else { return false }
            // One representation per gesture. Never ask URL Transferable to
            // inspect an internal item (even if its payload later fails).
            let custom = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier) }
            guard custom.isEmpty || custom.count == providers.count else { return false }
            if custom.isEmpty {
                do {
                    if let reads = try QuickDropFileRead.beginImages(providers) {
                        return receiveComposerImages(.success(reads), owner: session.id)
                    }
                } catch { return receiveComposerImages(.failure(error), owner: session.id) }
            }
            let selected = custom.isEmpty ? providers : custom
            guard !custom.isEmpty || selected.allSatisfy({ $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
            let owner = session.id
            let controller = chat
            let reads = selected.map { provider in
                let type: UTType = custom.isEmpty ? .fileURL : .workflowCanvasItem
                return WorkflowCanvasTransfer.beginDataRead(provider, type: type)
            }
            Task { @MainActor in
                do {
                    var items: [WorkflowCanvasTransfer] = [], urls: [URL] = []
                    for read in reads {
                        let bytes = try await WorkflowCanvasTransfer.consumeDataRead(read)
                        guard model.projectSession.chat === controller, !controller.isDiscarding, composerIsCurrent(owner) else { return }
                        if custom.isEmpty {
                            guard let url = URL(dataRepresentation: bytes, relativeTo: nil) else { throw CocoaError(.fileReadCorruptFile) }
                            urls.append(url)
                        } else { items.append(try WorkflowCanvasTransfer.decode(bytes)) }
                    }
                    guard !Task.isCancelled, model.projectSession.chat === controller, !controller.isDiscarding, composerIsCurrent(owner) else { return }
                    if custom.isEmpty { await importURLs(urls, sessionID: owner) }
                    else { await importSharedAssets(items, sessionID: owner) }
                } catch {
                    guard !Task.isCancelled, model.projectSession.chat === controller, !controller.isDiscarding, composerIsCurrent(owner) else { return }
                    report(error.localizedDescription, for: owner, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
                }
            }
            return true
        }
    }

    private func receiveComposerImages(_ result: Result<[QuickDropFileRead], Error>, owner: UUID) -> Bool {
        let controller = chat
        let current = {
            workspaceVisible && model.projectSession.chat === controller && !controller.isDiscarding &&
                controller.saveIssue == nil && composerIsCurrent(owner) &&
                !controller.state.sessions.contains { $0.id == owner && ($0.archived || $0.contextChoices?.deletedAt != nil) }
        }
        guard current() else { return false }
        Task { @MainActor in
            do {
                let files = try await QuickDropFileRead.consume(result.get(), isCurrent: current)
                defer { withExtendedLifetime(files) {} }
                guard !Task.isCancelled, current() else { return }
                await importURLs(files.map(\.url), sessionID: owner)
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, current() else { return }
                let issue = DIssue(presenting: error, fallbackCode: "viewer.imageUnreadable")
                report(issue.reason, for: owner, code: issue.code, arguments: issue.arguments ?? [:])
            }
        }
        return true
    }

    func composerOwner(_ captured: UUID, creating: Bool) throws -> UUID? {
        switch ChatComposerIdentity.resolve(captured: captured, empty: emptyDraftSession.id,
            created: nil, selected: chat.state.selectedSessionID) {
        case .current(let id): return id
        case .empty:
            guard creating else { return nil }
            let id = try chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"),
                id: emptyDraftSession.id, initialDraft: emptyDraftSession.draft)
            emptyDraftSession.draft = ""
            return id
        case .stale: return nil
        }
    }
    func composerIsCurrent(_ captured: UUID) -> Bool {
        ChatComposerIdentity.resolve(captured: captured, empty: emptyDraftSession.id,
            created: nil, selected: chat.state.selectedSessionID) != .stale
    }
    func editComposer(_ value: String, captured: UUID) {
        do {
            if ChatComposerIdentity.resolve(captured: captured, empty: emptyDraftSession.id,
                created: nil, selected: chat.state.selectedSessionID) == .empty {
                guard !value.isEmpty else { emptyDraftSession.draft = ""; return }
                do {
                    try chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"),
                        id: emptyDraftSession.id, initialDraft: value)
                    emptyDraftSession.draft = ""
                } catch {
                    // No session exists yet to own this first rejected paste.
                    if isStorageDecision(ChatToolIssue.code(error)) {
                        // Retain this input in the normal unsaved draft path whenever
                        // the empty session fits. The controller guards close and retry.
                        if let id = try? chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"),
                                                         id: emptyDraftSession.id) {
                            try chat.updateDraft(value, sessionID: id)
                            emptyDraftSession.draft = ""
                            rejectedDraftOwner = nil
                            return
                        }
                        rejectedDraftOwner = ObjectIdentifier(chat)
                        emptyDraftSession.draft = value
                    }
                    throw error
                }
            } else if let id = try composerOwner(captured, creating: false) {
                try chat.updateDraft(value, sessionID: id)
            }
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    static func hasModel(_ session: ChatSession) -> Bool {
        session.configuration?.parameters["modelID"]?.string?.isEmpty == false
    }

    private var composerShortcutHint: String {
        workflowText(language, model.chatDisplaySettings.preferences.sendShortcut == .return
            ? "refinement.chat.returnHint" : "refinement.chat.commandHint")
    }

    private func thinkingOptions(_ field: WorkflowFieldDefinition, _ node: WorkflowNode) -> ([String], String)? {
        let value = WorkflowParameterPresentation.value(field, node: node)
        switch (field.kind, value) {
        case (.flag, .flag(let enabled)): return (["on", "off"], enabled ? "on" : "off")
        case (.choice(let values), _): return (values, value.string ?? "model")
        default: return nil
        }
    }

    @ViewBuilder private func thinkingMenu(_ session: ChatSession) -> some View {
        if let node = session.configuration,
           let field = WorkflowRegistry.standard.definition(for: node)?.fields.first(where: { $0.id == "thinking" }),
           let (options, selected) = thinkingOptions(field, node) {
            let title = workflowText(language, "chat.thinking." + selected)
            WorkbenchMenu(title, keyboardFocusable: true) {
                WorkbenchMenuForEach(["model", "on", "off"].filter(options.contains), id: \.self) { value in
                    WorkbenchMenuAction(workflowText(language, "chat.thinking.item." + value), checked: value == selected) {
                        changeParameter("thinking", value: field.kind == .flag ? .flag(value == "on") : .text(value),
                                        node: node, sessionID: session.id)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(title).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(1).help(title)
                    Image(systemName: "chevron.down").workbenchSheetFont(WorkbenchDesign.Font.caption)
                }.padding(.horizontal, 8).frame(minHeight: WorkbenchDesign.Height.control).contentShape(Capsule())
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule)).workbenchPanel(in: Capsule())
                .disabled(chat.isRunning || chat.saveIssue != nil || chat.pendingSaveAttemptID != nil || session.archived)
                .help(title + " · " + workflowText(language, "chat.thinking.help"))
                .accessibilityLabel(title).accessibilityIdentifier("chat-thinking-menu")
        }
    }

    func ownsGeneration(_ id: UUID) -> Bool {
        guard chat.canStopGeneration else { return false }
        if chat.mediaRunID != nil { return chat.activeToolSessionID == id }
        return chat.activeSessionID == id || chat.preparingSendSessionID == id
    }

    @ViewBuilder private func composerSubmitButton(_ session: ChatSession) -> some View {
        if ownsGeneration(session.id) {
            let requestID = chat.stopRequestID
            Button {
                guard chat.state.selectedSessionID == session.id, ownsGeneration(session.id) else { return }
                if let requestID { chat.requestStop(for: requestID) }
            } label: {
                Image(systemName: "stop.fill").font(.system(size: WorkbenchDesign.Icon.compactAction))
            }
            .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.composerControl, fill: WorkbenchDesign.Ink.iconHover))
            .disabled(chat.isCancelling || requestID == nil)
            .opacity(chat.isCancelling ? WorkbenchDesign.Ink.disabled : 1)
            .accessibilityLabel(chat.isCancelling
                ? newLabel("stopping")
                : label("stop", "停止当前生成"))
            .accessibilityIdentifier("chat-stop")
            .help(newLabel(chat.isCancelling ? "stopping" : "stopHelp"))
            .chatMeasured("composer-stop", probe: layoutProbe)
            .transition(.identity)
        } else {
            let hint = chat.canStopGeneration ? workflowText(language, "chat.otherRunning.help") :
                (Self.hasModel(session) ? composerShortcutHint : workflowText(language, "chat.start.first"))
            let sendTitle = label("send", "发送")
            let canSend = !submittingFromComposer && chat.rejectedPrompts[session.id] == nil &&
                ChatRunAdmission.allowsSend(session, isRunning: chat.isRunning,
                    hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
                    invalidFields: chat.invalidParameterFields)
            Button { submitFromComposer(session.id) } label: {
                Image(systemName: "arrow.up").font(.system(size: WorkbenchDesign.Icon.action))
            }
                .buttonStyle(ChatComposerButtonStyle())
                .accessibilityLabel(sendTitle)
                .help(hint)
                .accessibilityHint(hint)
                .accessibilityIdentifier("chat-send")
                .disabled(!canSend)
                .disabledWorkbenchAction(chat.canStopGeneration, label: sendTitle, help: hint, identifier: "chat-send")
                .chatMeasured("composer-send", probe: layoutProbe)
                .transition(.identity)
        }
    }

    private var composerSpeechButton: some View {
        let title = workflowText(language, "refinement.chat.speech")
        return Button { speechExpanded.toggle() } label: {
            Image(systemName: "mic").font(.system(size: WorkbenchDesign.Icon.largeAction))
        }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.composerControl))
            .help(title).accessibilityLabel(title)
            .accessibilityIdentifier("chat-speech-toggle")
    }

    func attachmentMenu(_ session: ChatSession, sidebar: Bool) -> some View {
        let title = newLabel("addMaterials")
        let editable = !session.archived && session.contextChoices?.deletedAt == nil
        return WorkbenchMenu(title, keyboardFocusable: true) {
            WorkbenchMenuAction(workflowText(language, "close04.chat.chooseFiles"), systemImage: "doc", id: "files") {
                guard composerIsCurrent(session.id), !filePanelBusy else { return }
                Task { await chooseAttachments(for: session.id) }
            }.disabled(filePanelBusy || !editable)
            if sidebar {
                WorkbenchMenuAction(workflowText(language, "close04.chat.chooseLibrary"), systemImage: "books.vertical",
                    id: "library", action: onOpenLibrary)
                WorkbenchMenuAction(workflowText(language, "close04.chat.importProject"), systemImage: "square.and.arrow.down",
                    id: "import", action: onImportAsset).help(importTargetTitle)
                WorkbenchMenuDivider()
            }
            WorkbenchMenuAction(newLabel("projectAttachments"), systemImage: "folder", id: "project-assets") {
                guard composerIsCurrent(session.id), !filePanelBusy else { return }
                present(.projectAttachments(session.id))
            }.disabled(filePanelBusy || !editable)
            WorkbenchMenuAction(newLabel("pasteAttachments"), systemImage: "document.on.clipboard", id: "paste") {
                Task { await pasteAttachments(sessionID: session.id) }
            }.disabled(!editable).accessibilityIdentifier(sidebar ? "chat-paste-attachments-sidebar" : "chat-paste-attachments")
            WorkbenchMenuDivider()
            if sidebar {
                WorkbenchSubmenu(newLabel("importOptions")) {
                    WorkbenchMenuToggle(newLabel("importOCR"), isOn: $ocrImport)
                }
            } else {
                WorkbenchMenuAction(newLabel("importOCR"), checked: ocrImport, id: "ocr") { ocrImport.toggle() }
            }
        } label: { Image(systemName: "plus").font(.system(size: WorkbenchDesign.Icon.action)) }
            .buttonStyle(ChatChromeIconStyle(diameter: sidebar ? WorkbenchDesign.Height.control : WorkbenchDesign.Height.composerControl,
                fill: sidebar ? 0 : WorkbenchDesign.Ink.block))
            .help(title).accessibilityLabel(title).accessibilityIdentifier(sidebar ? "chat-attachments-sidebar-menu" : "chat-attachments-menu")
            .disabled(!sidebar && (filePanelBusy || !editable))
    }

    var chatCommands: WorkbenchChatCommands {
        let controller = chat, id = chat.state.selectedSessionID
        let requestID = id.map(ownsGeneration) == true ? controller.stopRequestID : nil
        func command(_ title: String, enabled: Bool, _ perform: @escaping () -> Void) -> WorkbenchGenerationCommand {
            .init(title: title, isEnabled: workspaceVisible && enabled && !filePanelBusy) {
                guard workspaceVisible, commandScope.permitsVisibleCommands, chat === controller, chat.state.selectedSessionID == id, !filePanelBusy else { return }
                perform()
            }
        }
        return .init(importConversation: command(newLabel("importConversation"),
            enabled: chat.isLoaded && chat.saveIssue == nil && !chat.isDiscarding) {
                Task { guard importOwnerIsCurrent(controller, sessionID: id) else { return }; await importConversation() }
            }, run: command(label("send", "发送"), enabled: !submittingFromComposer && !chat.canStopGeneration &&
                (session.map { chat.rejectedPrompts[$0.id] == nil && ChatRunAdmission.allowsSend($0, isRunning: chat.isRunning,
                    hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
                    invalidFields: chat.invalidParameterFields) } ?? false)) { if let id { submitFromComposer(id) } },
            stop: command(CommonText.stopGeneration.text(language), enabled: requestID != nil && !chat.isCancelling) {
                if let requestID { controller.requestStop(for: requestID) }
            },
            retrySave: chat.pendingSaveAttemptID != nil || chat.saveIssue != nil ? command(CommonText.retrySaving.text(language), enabled: !chat.isRunning) { Task { await controller.retrySave() } } : nil)
    }

    private func submitFromComposer(_ captured: UUID) {
        guard !submittingFromComposer, !chat.canStopGeneration,
              let sessionID = try? composerOwner(captured, creating: false), let session = chat.state.sessions.first(where: { $0.id == sessionID }),
              (chat.rejectedPrompts[session.id] == nil && ChatRunAdmission.allowsSend(session, isRunning: chat.isRunning,
                hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
                invalidFields: chat.invalidParameterFields)) else { return }
        submittingFromComposer = true
        Task {
            defer { submittingFromComposer = false }
            await run(sessionID: sessionID) { try await chat.send(sessionID: sessionID) }
        }
    }

    private func attachmentIcon(_ item: ChatAttachment) -> String {
        WorkflowResourceCategory.libraryKind(item.reference.kind).symbol
    }

    private func removeAttachment(_ item: ChatAttachment, _ owner: UUID) {
        perform(sessionID: owner) { try chat.removeAttachment(item.id, sessionID: owner) }
    }

    @WorkbenchMenuBuilder private func attachmentActions(_ item: ChatAttachment, _ owner: UUID) -> WorkbenchMenuRows {
        let items = chat.state.sessions.first(where: { $0.id == owner })?.attachments ?? []
        WorkbenchMenuAction(newLabel("attachmentEarlier")) {
            perform(sessionID: owner) { try chat.moveAttachment(item.id, by: -1, sessionID: owner) }
        }.disabled(items.first?.id == item.id)
        WorkbenchMenuAction(newLabel("attachmentLater")) {
            perform(sessionID: owner) { try chat.moveAttachment(item.id, by: 1, sessionID: owner) }
        }.disabled(items.last?.id == item.id)
        WorkbenchMenuDivider()
        WorkbenchMenuAction(label("remove", "移除"), role: .destructive) { removeAttachment(item, owner) }
    }

    private var attachmentHeight: CGFloat {
        max(WorkbenchDesign.Height.control, ceil(CGFloat(model.chatDisplaySettings.preferences.textPointSize) * 1.4))
    }

    private func attachmentChip(_ item: ChatAttachment, sessionID: UUID) -> some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        return HStack(spacing: 4) {
            Button { present(.preview(item.reference)) } label: {
                HStack(spacing: 6) {
                    Image(systemName: attachmentIcon(item)).font(.system(size: 12))
                    Text(item.name).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(1).truncationMode(.middle).frame(maxWidth: attachmentHeight * 6)
                }.frame(minHeight: attachmentHeight).contentShape(Capsule())
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: 0)).help(item.name)
            Button { removeAttachment(item, sessionID) } label: {
                Image(systemName: "xmark").workbenchSheetFont(WorkbenchDesign.Font.caption)
            }.buttonStyle(ChatChromeIconStyle(diameter: attachmentHeight - WorkbenchDesign.Space.contentInset))
                .help(label("remove", "移除")).accessibilityLabel(label("remove", "移除"))
                .accessibilityIdentifier("chat-attachment-remove-" + item.id.uuidString)
        }
        .padding(.leading, 10).padding(.trailing, 6).frame(minHeight: attachmentHeight)
        .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
        .modifier(WorkbenchGestureFeedback(shape: WorkbenchControlShape.capsule, ink: palette.foregroundColor, hoverOpacity: WorkbenchDesign.Ink.hover))
        .workbenchContextMenu(shape: .capsule) { attachmentActions(item, sessionID) }
    }

    func attachmentRow(_ item: ChatAttachment, removable: Bool, sessionID: UUID) -> some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let more = clarity("more")
        let kind = attachmentKind(item.reference.kind)
        return HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Button { present(.preview(item.reference)) } label: {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Image(systemName: attachmentIcon(item)).accessibilityHidden(true)
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !removable { Text(kind).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                }.frame(minHeight: WorkbenchDesign.Height.row).contentShape(Rectangle())
            }.buttonStyle(ChatRowButtonStyle()).help(item.name + " · " + kind)
                .accessibilityLabel(label("preview", "预览") + " · " + item.name + " · " + kind)
            if removable {
                WorkbenchMenu(more) { attachmentActions(item, sessionID) } label: { Image(systemName: "ellipsis") }
                    .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                    .accessibilityLabel(more + " · " + item.name).help(more)
            }
        }
            .modifier(WorkbenchGestureFeedback(shape: WorkbenchControlShape.block, ink: palette.foregroundColor, hoverOpacity: WorkbenchDesign.Ink.hover))
            .chatMeasured("attachment-\(item.id.uuidString)", probe: layoutProbe)
    }

    func readiness(_ id: String) -> String {
        switch model.projectSession.explicitModelReadiness[id] ?? .unknown {
        case .available: workflowText(language, "workflow.preparation.ready")
        case .unprepared: label("unprepared", "需要准备模型文件")
        case .unavailable: label("unavailable", "文件或授权暂不可用")
        case .unsupported: label("unsupported", "当前入口未适配")
        case .unknown: label("unknown", "准备状态待核验")
        }
    }
    func status(_ attempt: ChatAttempt) -> String {
        return workflowText(language, attempt.proposedMediaGeneration
            ? "chat.requestField.response.responseToolCalls" : "chat.status." + attempt.status.rawValue)
    }
    private func attachmentKind(_ kind: WorkflowDataKind) -> String {
        switch kind {
        case .text: label("kind.text", "文字")
        case .image: label("kind.image", "图像")
        case .video: label("kind.video", "视频")
        case .document: newLabel("kind.document")
        default: kind.rawValue
        }
    }
}
