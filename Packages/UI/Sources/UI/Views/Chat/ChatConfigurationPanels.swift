import DWorkbench
import Foundation
import SwiftUI

/// Commands shared by the hosted panels and their controller-backed presentation tests.
@MainActor enum ChatConfigurationActions {
    static func matchesFrozenInput(_ candidate: ChatAttempt, source: ChatAttempt) -> Bool {
        candidate.sessionID == source.sessionID && candidate.userMessageID == source.userMessageID &&
        candidate.messagesJSON == source.messagesJSON && candidate.inputs == source.inputs &&
        candidate.systemPrompt == source.systemPrompt
    }

    static func answers(in session: ChatSession, source: ChatAttempt) -> [ChatAttempt] {
        session.attempts.filter { matchesFrozenInput($0, source: source) }
    }

    static func canCompare(_ session: ChatSession, source: ChatAttempt, chat: ChatController) -> Bool {
        chat.isLoaded && source.sessionID == session.id &&
        session.attempts.contains(where: { $0.id == source.id }) &&
        source.status != .running && source.status != .saving &&
        ChatRunAdmission.allows(session, isRunning: chat.isRunning,
            hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
            invalidFields: chat.invalidParameterFields)
    }

    static func canChoose(_ session: ChatSession, attempt: ChatAttempt, chat: ChatController) -> Bool {
        chat.isLoaded && !session.archived && session.contextChoices?.deletedAt == nil &&
        !chat.isRunning && chat.pendingSaveAttemptID == nil && chat.saveIssue == nil &&
        attempt.sessionID == session.id && attempt.status != .running && attempt.status != .saving &&
        !(attempt.response?.finalText ?? attempt.rawText).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        session.messages.contains(where: { $0.id == attempt.assistantMessageID && $0.attemptID == attempt.id })
    }

    static func choose(_ attempt: ChatAttempt, sessionID: UUID, chat: ChatController) throws {
        guard let session = chat.state.sessions.first(where: { $0.id == sessionID }),
              canChoose(session, attempt: attempt, chat: chat) else {
            throw WorkflowIssue("请等待回答和保存完成，并在原对话中选择。", code: "chat.error.configurationBusy")
        }
        try chat.selectLeaf(attempt.assistantMessageID, sessionID: sessionID)
    }

    static func compareCurrent(_ source: ChatAttempt, sessionID: UUID,
                               chat: ChatController) async throws {
        guard let session = chat.state.sessions.first(where: { $0.id == sessionID }),
              canCompare(session, source: source, chat: chat),
              let configuration = session.configuration else {
            throw WorkflowIssue("当前对话或模型参数尚不能提交比较。", code: "chat.error.compareUnavailable")
        }
        try await chat.compare(source.id, configuration: configuration, sessionID: sessionID)
    }

    static func savePreset(_ draft: ChatPromptPreset, captureCurrentConfiguration: Bool,
                           sessionID: UUID?, chat: ChatController) throws {
        var preset = draft
        if captureCurrentConfiguration {
            guard let sessionID, let session = chat.state.sessions.first(where: { $0.id == sessionID }),
                  !chat.hasInvalidParameterText(sessionID: sessionID),
                  let configuration = session.configuration else {
                throw WorkflowIssue("请先完成参数输入并选择模型，再保存当前配置。", code: "chat.error.saveConfiguration")
            }
            preset.configuration = configuration
        }
        try chat.setPreset(preset)
    }
}

/// Lead supplies the scoped import/export file UI. Editing stays local until Save;
/// applying is a separate, explicit conversation change.
struct ChatPresetsPanel: View {
    @Environment(\.dLanguageStore) private var language
    let chat: ChatController
    let isAvailable: @MainActor () -> Bool
    let sessionID: UUID?
    let onImport: () -> Void
    let showsHeading: Bool
    let onExport: ([ChatPromptPreset]) -> Void

    @State private var editingID: UUID?
    @State private var editorOpen = false
    @State private var draftLoaded = false
    @State private var name = ""
    @State private var prompt = ""
    @State private var selectionInstruction = ""
    @State private var captureConfiguration = false
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    @State private var closeSaveApplied = false
    @State private var saving = false

    init(chat: ChatController, sessionID: UUID?, onImport: @escaping () -> Void,
         onExport: @escaping ([ChatPromptPreset]) -> Void, showsHeading: Bool = true, isAvailable: @escaping @MainActor () -> Bool = { true }) {
        self.chat = chat; self.isAvailable = isAvailable
        self.sessionID = sessionID
        self.onImport = onImport
        self.onExport = onExport; self.showsHeading = showsHeading
    }

    private var session: ChatSession? { chat.state.sessions.first { $0.id == sessionID } }
    private var original: ChatPromptPreset? { chat.state.presets.first { $0.id == editingID } }
    private var invalidCapture: Bool {
        captureConfiguration && (session?.configuration == nil || (sessionID.map { chat.hasInvalidParameterText(sessionID: $0) } ?? false))
    }
    private var validName: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 256
    }

    private func text(_ key: String, _ english: String, _ chinese: String) -> String {
        workflowText(language, "chat.config." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = (error as? WorkflowIssue)?.arguments ?? [:] }
    }
    private func load(_ preset: ChatPromptPreset?) {
        editingID = preset?.id
        name = preset?.name ?? ""
        prompt = preset?.prompt ?? ""
        selectionInstruction = preset?.selectionInstruction ?? ""
        captureConfiguration = false
        issue = nil
        editorOpen = true; draftLoaded = true
    }
    private func save() {
        guard isAvailable() else { issue = workflowText(language, "chat.organization.defaults.targetChanged"); return }
        guard validName, !invalidCapture else { return }
        guard editingID == nil || original != nil else {
            issue = text("removed", "This preset was removed. Create a new preset to save these edits.",
                "此预设已被删除。请新建预设以保存编辑。")
            return
        }
        let instruction = selectionInstruction.isEmpty ? nil : selectionInstruction
        let preset = ChatPromptPreset(id: editingID ?? UUID(), name: name, prompt: prompt,
            configuration: original?.configuration,
            selectionInstruction: instruction)
        perform { try ChatConfigurationActions.savePreset(preset,
            captureCurrentConfiguration: captureConfiguration, sessionID: sessionID, chat: chat) }
        if issue == nil { editorOpen = false; draftLoaded = false }
    }
    private func saveAndFlush() async throws {
        guard isAvailable() else { throw WorkflowIssue(workflowText(language, "chat.organization.defaults.targetChanged")) }
        saving = true; defer { saving = false }
        if !closeSaveApplied {
            save()
            guard issue == nil, !draftLoaded else {
                throw WorkflowIssue(issue ?? text("closeSaveInvalid", "Complete a valid preset name and settings before saving.", "请填写有效的预设名称并完成参数后再保存。"))
            }
            closeSaveApplied = true; editorOpen = true; draftLoaded = true
        }
        do {
            try await chat.flush()
            guard isAvailable() else { throw WorkflowIssue(workflowText(language, "chat.organization.defaults.targetChanged")) }
            issue = nil
            closeSaveApplied = false; editorOpen = false; draftLoaded = false
        } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = (error as? WorkflowIssue)?.arguments ?? [:]; throw error }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeading { Text(text("presets", "Chat presets", "聊天预设")).font(.headline) }
            Text(text("future", "Applying a preset changes future answers only.", "应用预设只影响之后的回答。"))
                .font(.caption).foregroundStyle(.secondary)
            if chat.state.presets.isEmpty {
                Text(text("empty", "No saved presets", "尚无已保存预设"))
                    .foregroundStyle(.secondary)
            }
            ForEach(chat.state.presets) { preset in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preset.name).lineLimit(1)
                        Text(preset.configuration == nil
                            ? text("promptOnly", "Answer rules only", "仅回答规则")
                            : text("withSettings", "Answer rules and model settings", "回答规则与模型设置"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button(text("apply", "Apply", "应用")) {
                        if let sessionID { perform { try chat.applyPreset(preset.id, sessionID: sessionID) } }
                    }
                    .disabled(session == nil || session?.archived == true || session?.contextChoices?.deletedAt != nil || !chat.isLoaded || chat.saveIssue != nil)
                    .accessibilityIdentifier("chat-preset-apply-\(preset.id.uuidString)")
                    WorkbenchMenu {
                        WorkbenchMenuAction(text("edit", "Edit…", "编辑…")) { load(preset) }
                        WorkbenchMenuAction(text("duplicate", "Duplicate", "复制")) {
                            perform { _ = try chat.copyPreset(preset.id,
                                name: preset.name + text("copySuffix", " Copy", " 副本")) }
                        }
                        WorkbenchMenuAction(text("delete", "Delete", "删除"), role: .destructive) {
                            perform { try chat.removePreset(preset.id) }
                            if editingID == preset.id && issue == nil { editorOpen = false }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton)
                        .accessibilityLabel(text("presetActions", "Preset actions", "预设操作") + ": " + preset.name)
                }
            }.disabled(closeSaveApplied)
            HStack {
                Button(text("new", "New chat preset…", "新建聊天预设…")) { load(nil) }
                Spacer()
                Button(text("import", "Import…", "导入…"), action: onImport)
                Button(text("export", "Export all chat presets…", "导出全部聊天预设…")) { onExport(chat.state.presets) }
                    .help(workflowText(language, "chat.config.exportHelp"))
                    .disabled(chat.state.presets.isEmpty)
            }.disabled(closeSaveApplied)
            if editorOpen { editor }
            if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(saving)
        .workbenchCloseProtection(isDirty: closeSaveApplied || (draftLoaded && (name != (original?.name ?? "") || prompt != (original?.prompt ?? "") || selectionInstruction != (original?.selectionInstruction ?? "") || captureConfiguration)), isSaving: saving, allowsDiscard: !closeSaveApplied, save: saveAndFlush)
        .onChange(of: sessionID) { _, _ in
            if draftLoaded || closeSaveApplied { return }
            editorOpen = false
            editingID = nil
            issue = nil
        }
    }

    private var editor: some View {
        DisclosureGroup(isExpanded: Binding(get: { editorOpen }, set: { if !closeSaveApplied && !saving { editorOpen = $0 } })) {
            VStack(alignment: .leading, spacing: 8) {
                Group {
                TextField(text("name", "Name", "名称"), text: $name)
                    .accessibilityLabel(text("name", "Name", "名称"))
                    .accessibilityIdentifier("chat-preset-name")
                Text(text("system", "System prompt", "系统提示"))
                TextSourcesQuestionEditor(value: prompt, editEpoch: 0, isEditable: !closeSaveApplied && !saving,
                    accessibilityIdentifier: "chat-preset-prompt", onEdit: { if !closeSaveApplied && !saving { prompt = $0 } })
                    .id("prompt:" + (editingID?.uuidString ?? "new"))
                    .accessibilityLabel(text("system", "System prompt", "系统提示"))
                    .frame(height: 90).workbenchInputSurface()
                Text(text("selection", "Selection instruction (optional)", "选段指令（可选）"))
                TextSourcesQuestionEditor(value: selectionInstruction, editEpoch: 0, isEditable: !closeSaveApplied && !saving,
                    accessibilityIdentifier: "chat-preset-selection", onEdit: { if !closeSaveApplied && !saving { selectionInstruction = $0 } })
                    .id("selection:" + (editingID?.uuidString ?? "new"))
                    .accessibilityLabel(text("selection", "Selection instruction (optional)", "选段指令（可选）"))
                    .frame(height: 70).workbenchInputSurface()
                Toggle(text(editingID == nil ? "capture" : "updateConfiguration", "Save model and parameters", "保存模型和参数"),
                    isOn: $captureConfiguration)
                    .help(editingID == nil ? "" : text("updateConfigurationHelp", "", ""))
                    .disabled(session?.configuration == nil)
                if invalidCapture {
                    Text(text("invalid", "Finish the current numeric input before capturing settings.",
                        "请先完成当前数值输入，再保存参数。"))
                        .font(.caption).foregroundStyle(.red)
                }
                }.disabled(closeSaveApplied)
                HStack {
                    Button(text("restore", "Restore saved version", "恢复已保存版本")) { load(original) }
                        .disabled(original == nil || closeSaveApplied)
                        .help(text("restoreHelp", "", ""))
                    Spacer()
                    Button(text("cancel", "Cancel", "取消")) { editorOpen = false; draftLoaded = false; issue = nil }
                        .disabled(closeSaveApplied)
                    Button(closeSaveApplied ? workflowText(language, "chat.retrySave") : text("save", "Save chat preset", "保存聊天预设")) {
                        Task {
                            guard !saving else { return }
                            do { try await saveAndFlush() } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = (error as? WorkflowIssue)?.arguments ?? [:] }
                        }
                    }
                        .disabled(!isAvailable() || !chat.isLoaded || (!closeSaveApplied &&
                            (!validName || invalidCapture || prompt.utf8.count > 65_536 ||
                             selectionInstruction.utf8.count > 16_384 || chat.saveIssue != nil)))
                        .accessibilityIdentifier("chat-preset-save")
                }
            }.padding(.top, 8)
        } label: {
            Text(original == nil ? text("create", "New chat preset", "新建聊天预设") :
                text("editTitle", "Edit chat preset", "编辑聊天预设"))
        }
        .accessibilityIdentifier("chat-preset-editor")
    }
}

/// The source attempt and every displayed candidate share one exact frozen request.
/// Model choice remains in the main top bar; this panel never starts inference implicitly.
struct ChatComparisonPanel: View {
    @Environment(\.dLanguageStore) private var language
    let chat: ChatController
    let sessionID: UUID
    let sourceAttemptID: UUID
    let onClose: () -> Void
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueArguments: [String: String] = [:]
    @State private var issueCode: String?

    init(chat: ChatController, sessionID: UUID, sourceAttemptID: UUID,
         onClose: @escaping () -> Void) {
        self.chat = chat
        self.sessionID = sessionID
        self.sourceAttemptID = sourceAttemptID
        self.onClose = onClose
    }

    private var session: ChatSession? { chat.state.sessions.first { $0.id == sessionID } }
    private var source: ChatAttempt? { session?.attempts.first { $0.id == sourceAttemptID } }
    private func text(_ key: String, _ english: String, _ chinese: String) -> String {
        workflowText(language, "chat.config." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil; issueCode = nil }
        catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = (error as? WorkflowIssue)?.arguments ?? [:] }
    }
    private func launch(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action(); issue = nil; issueCode = nil }
            catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = (error as? WorkflowIssue)?.arguments ?? [:] }
        }
    }
    private func status(_ attempt: ChatAttempt) -> String {
        let english: String = switch attempt.status {
        case .running: "Running"; case .completed: "Completed"; case .partial: "Partial"
        case .cancelled: "Cancelled"; case .failed: "Failed"; case .interrupted: "Interrupted"
        case .saving: "Saving"
        }
        let chinese: String = switch attempt.status {
        case .running: "生成中"; case .completed: "已完成"; case .partial: "部分完成"
        case .cancelled: "已取消"; case .failed: "失败"; case .interrupted: "已中断"
        case .saving: "保存中"
        }
        return text("status." + attempt.status.rawValue, english, chinese)
    }
    private func scalar(_ value: WorkflowScalar) -> String {
        switch value {
        case .text(let text): text
        case .integer(let number): String(number)
        case .decimal(let number): String(number)
        case .flag(let flag): workflowText(language, "chat.configurationValue." + (flag ? "on" : "off"))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(text("comparison", "Compare answers", "比较回答")).font(.headline)
                Spacer()
                Button(text("close", "Close", "关闭"), action: onClose)
                    .accessibilityIdentifier("chat-comparison-close")
            }
            if let session, let source {
                Text(text("fixedInput", "All answers below use the same frozen question, context, media, and system prompt.",
                    "下列回答使用同一份冻结的问题、上下文、媒体和系统提示。"))
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup(text("input", "Frozen input", "冻结输入")) {
                    if let user = session.messages.first(where: { $0.id == source.userMessageID }) {
                        Text(text("question", "Question", "问题") + ": " + user.text)
                            .textSelection(.enabled)
                    }
                    Text(text("system", "System prompt", "系统提示") + ": " + source.systemPrompt)
                        .textSelection(.enabled)
                    Text(text("mediaPorts", "Attachment types", "附件类型") + ": " +
                         (source.inputs.isEmpty ? "—" : source.inputs.keys.sorted().map { key in
                             WorkflowCanvasPresentation.portTitle(operationID: source.node.operationID, portID: key,
                                 fallback: key, input: true, language: language)
                         }.joined(separator: ", ")))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(ChatConfigurationActions.answers(in: session, source: source)) { attempt in
                            answer(attempt, session: session, source: source)
                        }
                    }.padding(.vertical, 4)
                }
                HStack {
                    Button(text("compareCurrent", "Compare with current model and settings", "用当前模型与参数新增比较")) {
                        launch { try await ChatConfigurationActions.compareCurrent(source,
                            sessionID: sessionID, chat: chat) }
                    }
                    .disabled(!ChatConfigurationActions.canCompare(session, source: source, chat: chat))
                    .accessibilityIdentifier("chat-comparison-new")
                    .help(text("compareHelp", "", ""))
                    Button(text("reproduce", "Reproduce source exactly", "精确重现原回答")) {
                        launch { try await chat.reproduce(sourceAttemptID, sessionID: sessionID) }
                    }
                    .disabled(!ChatRunAdmission.allowsReplay(session, attempt: source,
                        isRunning: chat.isRunning, hasPendingSave: chat.pendingSaveAttemptID != nil,
                        hasSaveIssue: chat.saveIssue != nil) || !chat.isLoaded)
                    .accessibilityIdentifier("chat-comparison-reproduce")
                    .help(workflowText(language, "chat.clarity.reproduceHelp"))
                }
                Text(text("draft", "Once selected, this answer will be used to continue the conversation. Your draft will be kept.",
                    "选择后，将以这条回答继续对话。输入框中的内容会保留。"))
                    .font(.caption).foregroundStyle(.secondary)
                if let originalError = source.issue {
                    Text(text("sourceIssue", "Error from the original answer", "原回答的错误信息") + ": " + ChatErrorText.display(originalError, code: source.issueCode, arguments: source.issueArguments ?? [:], language: language))
                        .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            } else {
                Text(text("missing", "The source answer is no longer in this conversation.", "原回答已不在此对话中。"))
                    .foregroundStyle(.secondary)
            }
            if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: sessionID) { _, _ in issue = nil }
        .onChange(of: sourceAttemptID) { _, _ in issue = nil }
    }

    private func answer(_ attempt: ChatAttempt, session: ChatSession, source: ChatAttempt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(attempt.id == source.id ? text("source", "Source", "原回答") :
                text("candidate", "Candidate", "候选回答"))
                .font(.subheadline.bold())
            Text(status(attempt)).font(.caption).foregroundStyle(.secondary)
            let descriptor = attempt.node.parameters["modelID"]?.string.flatMap {
                WorkflowModelRoutes.draftChoice(operationID: attempt.node.operationID, modelID: $0)
            }.flatMap { SharedLibraryProjection.descriptor(for: $0) }
            Text(text("model", "Model", "模型") + ": " + (descriptor?.title ?? workflowText(language, "chat.clarity.notRecorded")))
            ModelSpecificationFields(descriptor: descriptor, font: .caption)
                .font(.caption).textSelection(.enabled)
            Text(text("seed", "Seed", "种子") + ": " +
                 (attempt.node.parameters["seed"]?.string ?? "—"))
                .font(.caption).textSelection(.enabled)
            DisclosureGroup(text("settings", "Frozen settings", "冻结参数")) {
                ForEach(attempt.node.parameters.keys.sorted().filter {
                    !["modelID", "seed", "messagesJSON", "task", "outputMode"].contains($0)
                }, id: \.self) { key in
                    if let value = attempt.node.parameters[key] {
                        let definition = WorkflowRegistry.standard.operation(attempt.node.operationID)?.definition
                        let field = definition?.fields.first { $0.id == key }
                        let title = field.map { WorkflowCanvasPresentation.fieldTitle(operationID: attempt.node.operationID, field: $0, language: language) } ?? key
                        Text(title + ": " + (value.string.map { WorkflowCanvasPresentation.choiceTitle(fieldID: key, value: $0, language: language) } ?? scalar(value))).font(.caption).textSelection(.enabled)
                    }
                }
            }
            ScrollView {
                Text(attempt.response?.finalText ?? attempt.rawText).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 120, maxHeight: 260)
            if let issue = attempt.issue {
                WorkbenchIssueText(raw: issue, key: attempt.issueCode, arguments: attempt.issueArguments ?? [:]).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            Button(text("choose", "Choose this answer", "选择此回答")) {
                perform { try ChatConfigurationActions.choose(attempt, sessionID: sessionID, chat: chat) }
            }
            .disabled(!ChatConfigurationActions.canChoose(session, attempt: attempt, chat: chat))
            .accessibilityIdentifier("chat-comparison-choose-\(attempt.id.uuidString)")
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}
